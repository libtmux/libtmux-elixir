defmodule LibTmuxMcp.Session do
  @moduledoc false

  alias LibTmuxMcp.{Config, Message, PaneStream, Reference, Stdio, Tools}

  @max_work 4
  @max_queue 8
  @max_retained 16
  @max_retained_bytes 65_536
  @retention_ms 60_000
  @worker_ms 12_000
  @page_size 16

  defstruct [
    :config_path,
    :reader,
    :reader_ref,
    :writer,
    :writer_ref,
    :reference_key,
    :authorization,
    :closing,
    phase: :initial,
    busy_writer: false,
    jobs: %{},
    retained: %{},
    replies: :queue.new()
  ]

  def run(config_path) do
    {reader, reader_ref} = Stdio.reader(self())
    {writer, writer_ref} = Stdio.writer(self())

    loop(%__MODULE__{
      config_path: config_path,
      reader: reader,
      reader_ref: reader_ref,
      writer: writer,
      writer_ref: writer_ref,
      reference_key: :crypto.strong_rand_bytes(32)
    })
  end

  defp loop(%{closing: result, jobs: jobs}) when not is_nil(result) and map_size(jobs) == 0,
    do: result

  defp loop(state) do
    receive do
      {:frame, reader, line} when reader == state.reader and is_nil(state.closing) ->
        state = state |> expire() |> dispatch(Message.decode(line))
        loop(resume_input(state))

      {:checked, token, admission} ->
        loop(complete_authorization(state, token, admission))

      {:authorization_timeout, token} ->
        if match?(%{token: ^token}, state.authorization) do
          loop(close(state, {:error, :authorization_timeout}))
        else
          loop(state)
        end

      {:written, writer} when writer == state.writer ->
        loop(flush(%{state | busy_writer: false}))

      {:finished, token, result} ->
        loop(finished(state, token, result))

      {:worker_timeout, token} ->
        loop(expire_job(state, token))

      {:expire_retained, _token} ->
        loop(expire(state))

      {:DOWN, monitor, :process, _pid, reason} when monitor == state.reader_ref ->
        result = if reason == :normal, do: :ok, else: {:error, reason}
        loop(close(state, result))

      {:DOWN, monitor, :process, _pid, reason} when monitor == state.writer_ref ->
        loop(close(state, {:error, reason}))

      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.authorization.monitor ->
        authorization = state.authorization
        loop(complete_authorization(state, authorization.token, {:error, :authorization_failed}))

      {:DOWN, monitor, :process, _pid, _reason} ->
        case Enum.find(state.jobs, fn {_token, job} -> job.monitor == monitor end) do
          {token, job} ->
            result = {:error, %{error: job.failure || :worker_exit, certainty: :unknown}}
            loop(finished(state, token, result))

          nil ->
            loop(drop_dead_observation(state, monitor))
        end
    end
  end

  defp dispatch(state, :parse_error),
    do: emit(state, nil, Message.error(nil, -32700, "Parse error"))

  defp dispatch(state, :invalid),
    do: emit(state, nil, Message.error(nil, -32600, "Invalid request"))

  defp dispatch(%{phase: :initializing} = state, {:notification, "notifications/initialized", _}),
    do: %{state | phase: :ready}

  defp dispatch(state, {:notification, "notifications/cancelled", %{"requestId" => id}})
       when not is_nil(id) do
    jobs =
      Map.new(state.jobs, fn
        {token, %{request_id: ^id} = job} -> {token, %{job | cancelled: true}}
        entry -> entry
      end)

    replies = :queue.filter(fn {reply_id, _} -> reply_id != id end, state.replies)
    %{state | jobs: jobs, replies: replies}
  end

  defp dispatch(state, {:notification, _, _}), do: state

  defp dispatch(state, {:request, id, "ping", _}), do: emit(state, id, Message.result(id, %{}))

  defp dispatch(
         %{phase: :initial} = state,
         {:request, id, "initialize", %{"protocolVersion" => version}}
       )
       when is_binary(version) do
    emit(%{state | phase: :initializing}, id, Message.result(id, Message.initialize()))
  end

  defp dispatch(%{phase: phase} = state, {:request, id, _, _}) when phase != :ready,
    do: emit(state, id, Message.error(id, -32002, "Initialize the MCP session first"))

  defp dispatch(state, {:request, id, "tools/list", params}) when is_map(params) do
    if Map.drop(params, ["_meta"]) == %{} and is_map(Map.get(params, "_meta", %{})) do
      emit(state, id, Message.result(id, %{tools: Tools.catalogue()}))
    else
      emit(state, id, Message.error(id, -32602, "Invalid catalogue parameters"))
    end
  end

  defp dispatch(state, {:request, id, "tools/call", %{"name" => name} = params}) do
    if Enum.any?(state.jobs, fn {_, job} -> job.request_id == id end) do
      emit(state, id, Message.error(id, -32600, "Request ID already in use"))
    else
      authorize(state, id, name, Map.get(params, "arguments", %{}))
    end
  end

  defp dispatch(state, {:request, id, function, _}) do
    if function in ["initialize", "tools/list", "tools/call"] do
      emit(state, id, Message.error(id, -32602, "Invalid params"))
    else
      emit(state, id, Message.error(id, -32601, "Method not found"))
    end
  end

  defp authorize(state, id, name, arguments) do
    owner = self()
    token = make_ref()
    %{config_path: path, retained: retained, reference_key: key} = state

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          with {:ok, config} <- Config.load(path) do
            name
            |> Tools.prepare(arguments, config, key)
            |> check_manifest(retained)
          end

        send(owner, {:checked, token, result})
      end)

    timer = Process.send_after(owner, {:authorization_timeout, token}, Config.check_ms())
    %{state | authorization: %{id: id, token: token, pid: pid, monitor: monitor, timer: timer}}
  end

  defp check_manifest({:apply, server, binding, id, descriptor, config}, retained) do
    case Map.get(retained, id) do
      %{kind: :plan, server_id: ^server, binding: ^binding, workspace: workspace} ->
        with {:ok, path} <- Config.workspace(config, server, workspace),
             {:ok, _manifest, digest} <- Config.load_manifest(path) do
          {:apply, server, binding, id, descriptor, digest}
        else
          _ -> {:error, :plan_unavailable}
        end

      %{kind: :operation, server_id: ^server, binding: ^binding} ->
        {:error, :already_admitted}

      _ ->
        {:error, :plan_unavailable}
    end
  end

  defp check_manifest(admission, _retained), do: admission

  defp complete_authorization(%{authorization: %{token: token} = check} = state, token, admission) do
    Process.cancel_timer(check.timer)
    Process.demonitor(check.monitor, [:flush])

    %{state | authorization: nil}
    |> expire()
    |> admit(check.id, admission)
    |> resume_input()
  end

  defp complete_authorization(state, _token, _admission), do: state

  defp resume_input(%{closing: nil, authorization: nil} = state) do
    send(state.reader, {:next_frame, self()})
    state
  end

  defp resume_input(state), do: state

  defp admit(state, id, {:work, _}) when map_size(state.jobs) >= @max_work,
    do: tool_reply(state, id, {:error, :busy})

  defp admit(state, id, {:work, work}), do: start_job(state, id, nil, work)
  defp admit(state, id, {:reply, result}), do: tool_reply(state, id, result)
  defp admit(state, id, {:error, _} = error), do: tool_reply(state, id, error)

  defp admit(state, id, {:page, server, binding, cursor}) do
    case Map.get(state.retained, cursor) do
      %{kind: :page, server_id: ^server, binding: ^binding} = page ->
        show_page(state, id, page, cursor)

      _ ->
        tool_reply(state, id, {:error, :cursor_unavailable})
    end
  end

  defp admit(state, id, {:observation_open, work}) do
    cond do
      map_size(state.jobs) >= @max_work ->
        tool_reply(state, id, {:error, :busy})

      map_size(state.retained) >= @max_retained ->
        tool_reply(state, id, {:error, :retention_limit})

      true ->
        owner = self()
        start_job(state, id, nil, fn -> work.(owner) end)
    end
  end

  defp admit(state, id, {:observation_read, server, binding, token, after_cursor, limit}) do
    case Map.get(state.retained, token) do
      %{kind: :observation, server_id: ^server, binding: ^binding} = obs ->
        if map_size(state.jobs) >= @max_work do
          tool_reply(state, id, {:error, :busy})
        else
          start_job(state, id, {:observation_read, token}, fn ->
            Tools.read_observation(obs, token, after_cursor, limit)
          end)
        end

      _ ->
        tool_reply(state, id, {:error, :observation_unavailable})
    end
  end

  defp admit(state, id, {:observation_close, server, binding, token}) do
    case Map.get(state.retained, token) do
      %{kind: :observation, server_id: ^server, binding: ^binding} = obs ->
        stop_observation(obs)
        state = %{state | retained: Map.delete(state.retained, token)}
        tool_reply(state, id, {:ok, %{state: :closed}})

      _ ->
        tool_reply(state, id, {:error, :observation_unavailable})
    end
  end

  defp admit(state, id, {:stream_open, work}) do
    cond do
      map_size(state.jobs) >= @max_work ->
        tool_reply(state, id, {:error, :busy})

      map_size(state.retained) >= @max_retained ->
        tool_reply(state, id, {:error, :retention_limit})

      true ->
        start_job(state, id, nil, work)
    end
  end

  defp admit(state, id, {:stream_read, server, binding, descriptor, token, after_sequence}) do
    case Map.get(state.retained, token) do
      %{kind: :stream, server_id: ^server, binding: ^binding} = stream ->
        read_stream(state, id, stream, token, after_sequence, descriptor)

      _ ->
        tool_reply(state, id, {:error, :stream_unavailable})
    end
  end

  defp admit(state, id, {:stream_close, server, binding, token}) do
    case Map.get(state.retained, token) do
      %{kind: :stream, server_id: ^server, binding: ^binding} ->
        state = %{state | retained: Map.delete(state.retained, token)}
        tool_reply(state, id, {:ok, %{state: :closed, read_in_flight: reading?(state, token)}})

      _ ->
        tool_reply(state, id, {:error, :stream_unavailable})
    end
  end

  defp admit(state, id, {:operation, server, binding, operation}) do
    case Map.get(state.retained, operation) do
      %{kind: :operation, server_id: ^server, binding: ^binding, result: nil} ->
        tool_reply(state, id, {:ok, %{operation_id: operation, state: :running}})

      %{kind: :operation, server_id: ^server, binding: ^binding, result: result} ->
        tool_reply(state, id, result)

      _ ->
        tool_reply(state, id, {:error, :operation_unavailable})
    end
  end

  defp admit(state, id, {:apply, _server, _binding, _plan, _descriptor, _digest})
       when map_size(state.jobs) >= @max_work,
       do: tool_reply(state, id, {:error, :busy})

  defp admit(state, id, {:apply, server, binding, plan_id, descriptor, digest}) do
    if Enum.any?(state.jobs, fn {_, job} -> match?({:operation, _}, job.purpose) end) do
      tool_reply(state, id, {:error, :busy})
    else
      apply_plan(state, id, {server, binding}, plan_id, descriptor, digest)
    end
  end

  defp read_stream(state, id, stream, token, after_sequence, descriptor) do
    cond do
      after_sequence > stream.sequence ->
        tool_reply(state, id, {:error, :stream_cursor_invalid})

      stream.failure != nil ->
        tool_reply(state, id, PaneStream.reply(stream, token, after_sequence))

      map_size(state.jobs) >= @max_work or reading?(state, token) ->
        tool_reply(state, id, {:error, :busy})

      true ->
        ref = stream.ref

        start_job(state, id, {:stream_read, token, after_sequence}, fn ->
          Tools.capture(descriptor, ref)
        end)
    end
  end

  defp reading?(state, token) do
    Enum.any?(state.jobs, fn {_, job} -> match?({:stream_read, ^token, _}, job.purpose) end)
  end

  defp apply_plan(state, id, {server, binding}, plan_id, descriptor, digest) do
    with %{kind: :plan, server_id: ^server, binding: ^binding, digest: ^digest} = entry <-
           Map.get(state.retained, plan_id) do
      operation = %{kind: :operation, server_id: server, binding: binding, result: nil}
      state = put_retained(state, plan_id, with_expiry(operation))

      state =
        start_job(state, nil, {:operation, plan_id}, fn ->
          Tools.apply_workspace(descriptor, entry.plan)
        end)

      tool_reply(state, id, {:ok, %{operation_id: plan_id, state: :admitted}})
    else
      _ ->
        tool_reply(state, id, {:error, :plan_unavailable})
    end
  end

  defp start_job(state, request_id, purpose, work) do
    owner = self()
    token = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(owner, {:finished, token, safe(work)}) end)
    timer = Process.send_after(owner, {:worker_timeout, token}, @worker_ms)

    job = %{
      pid: pid,
      monitor: monitor,
      request_id: request_id,
      purpose: purpose,
      timer: timer,
      cancelled: false,
      failure: nil
    }

    %{state | jobs: Map.put(state.jobs, token, job)}
  end

  defp safe(work) do
    try do
      Tools.normalize(work.())
    rescue
      _ -> {:error, :tool_failed}
    end
  end

  defp expire_job(state, token) do
    case Map.get(state.jobs, token) do
      nil ->
        state

      job ->
        Process.exit(job.pid, :kill)
        %{state | jobs: Map.put(state.jobs, token, %{job | failure: :worker_deadline})}
    end
  end

  defp finished(state, token, result) do
    case Map.pop(state.jobs, token) do
      {nil, _} ->
        state

      {job, jobs} ->
        Process.cancel_timer(job.timer)
        Process.demonitor(job.monitor, [:flush])
        complete(expire(%{state | jobs: jobs}), job, result)
    end
  end

  defp complete(state, %{purpose: {:operation, operation}}, result) do
    {status, result} = response = operation_result(operation, result)
    entry = state.retained |> Map.fetch!(operation) |> with_expiry()
    finished = %{entry | result: response}

    if fits_retained?(operation, finished) and Message.tool_response_fits?(response) do
      put_retained(state, operation, finished)
    else
      summary = result |> Map.delete(:journal) |> Map.put(:journal_error, :result_limit)
      put_retained(state, operation, %{entry | result: {status, summary}})
    end
  end

  defp complete(%{closing: closing} = state, _job, result) when not is_nil(closing) do
    cleanup_unretained(result)
    state
  end

  defp complete(state, %{purpose: {:stream_read, token, after_sequence}} = job, result) do
    {state, reply} =
      case Map.get(state.retained, token) do
        %{kind: :stream} = stream ->
          entry = PaneStream.record(stream, result)

          entry =
            if fits_retained?(token, entry),
              do: entry,
              else: PaneStream.record(stream, {:error, :retention_limit})

          {put_retained(state, token, entry), PaneStream.reply(entry, token, after_sequence)}

        _ ->
          {state, {:error, :stream_unavailable}}
      end

    if job.cancelled, do: state, else: tool_reply(state, job.request_id, reply)
  end

  defp complete(state, %{cancelled: true}, result) do
    cleanup_unretained(result)
    state
  end

  defp complete(state, %{request_id: nil}, result) do
    cleanup_unretained(result)
    state
  end

  defp complete(state, %{purpose: {:observation_read, token}, request_id: id}, result) do
    case result do
      {:observation_read, ^token, cursor, reply} ->
        state =
          case Map.get(state.retained, token) do
            %{kind: :observation} = obs ->
              put_retained(state, token, %{obs | cursor: cursor})

            _ ->
              state
          end

        tool_reply(state, id, {:ok, reply})

      other ->
        tool_reply(state, id, other)
    end
  end

  defp complete(state, %{request_id: id}, {:retain_page, page}),
    do: show_page(state, id, Map.put(page, :kind, :page))

  defp complete(state, %{request_id: id}, {:retain_plan, plan, description}) do
    token = token()

    retain(state, id, token, Map.put(plan, :kind, :plan), %{
      plan_id: token,
      actions: description
    })
  end

  defp complete(state, %{request_id: id}, {:retain_observation, obs}) do
    token = token()
    entry = Map.put(obs, :kind, :observation)

    case retain_entry(state.retained, token, entry) do
      {:ok, retained} ->
        monitor = Process.monitor(obs.pid)
        timer = Process.send_after(self(), {:expire_retained, token}, @retention_ms)
        tracked = retained |> Map.fetch!(token) |> Map.merge(%{monitor: monitor, timer: timer})
        response = %{observation_id: token, epoch: obs.epoch, cursor: obs.cursor}

        tool_reply(
          put_retained(%{state | retained: retained}, token, tracked),
          id,
          {:ok, response}
        )

      {:error, _} = error ->
        stop_observation(entry)
        tool_reply(state, id, error)
    end
  end

  defp complete(state, %{request_id: id}, {:retain_stream, stream}) do
    token = token()
    {:ok, reply} = PaneStream.reply(stream, token, 0)
    retain(state, id, token, stream, reply)
  end

  defp complete(state, %{request_id: id}, result), do: tool_reply(state, id, result)

  defp operation_result(id, {:ok, result}),
    do: {:ok, Map.merge(result, %{operation_id: id, state: :completed})}

  defp operation_result(id, {:error, result}) when is_map(result),
    do: {:error, Map.merge(result, %{operation_id: id, state: :failed})}

  defp operation_result(id, {:error, reason}),
    do: {:error, %{operation_id: id, state: :failed, error: reason, certainty: :unknown}}

  defp show_page(state, id, page, previous \\ nil) do
    {rows, remaining} = Enum.split(page.rows, @page_size)
    target = {page.server_id, page.binding}

    reversed =
      Enum.reduce(rows, [], fn row, acc ->
        ref = Reference.issue(state.reference_key, target, page.entity, row.ref)
        [{row, %{row | ref: ref}} | acc]
      end)

    with {:ok, frame, next, remaining} <- page_frame(id, reversed, remaining, token()),
         {:ok, retained} <-
           retain_entry(Map.delete(state.retained, previous), next, %{page | rows: remaining}) do
      emit(%{state | retained: retained}, id, frame)
    else
      {:error, _} = error -> tool_reply(state, id, error)
    end
  rescue
    _ -> unencodable_reply(state, id)
  end

  defp page_frame(id, reversed, remaining, token) do
    cursor = if remaining == [], do: nil, else: token
    items = for {_row, item} <- Enum.reverse(reversed), do: item

    case Message.tool_frame(id, {:ok, %{items: items, next_cursor: cursor}}) do
      {:ok, frame} ->
        {:ok, frame, cursor, remaining}

      {:error, :response_limit} ->
        case reversed do
          [{row, _item} | [_ | _] = prefix] -> page_frame(id, prefix, [row | remaining], token)
          _ -> {:error, :result_limit}
        end
    end
  end

  defp retain(state, id, key, entry, response) do
    case retain_entry(state.retained, key, entry) do
      {:ok, retained} -> tool_reply(%{state | retained: retained}, id, {:ok, response})
      {:error, _} = error -> tool_reply(state, id, error)
    end
  end

  defp retain_entry(retained, nil, _entry), do: {:ok, retained}

  defp retain_entry(retained, key, entry) do
    entry = with_expiry(entry)

    if map_size(retained) < @max_retained and fits_retained?(key, entry) do
      {:ok, Map.put(retained, key, entry)}
    else
      {:error, :retention_limit}
    end
  end

  defp put_retained(state, key, entry),
    do: %{state | retained: Map.put(state.retained, key, entry)}

  defp with_expiry(entry), do: Map.put(entry, :expires, now() + @retention_ms)

  defp fits_retained?(key, entry), do: :erlang.external_size({key, entry}) <= @max_retained_bytes

  defp expire(state) do
    cutoff = now()

    retained =
      Map.reject(state.retained, fn
        {_key, %{kind: :operation, result: nil}} ->
          false

        {_key, %{kind: :observation, expires: expires} = entry} when expires <= cutoff ->
          stop_observation(entry)
          true

        {_key, entry} ->
          entry.expires <= cutoff
      end)

    %{state | retained: retained}
  end

  defp token, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  defp now, do: System.monotonic_time(:millisecond)

  defp tool_reply(state, id, result) do
    frame = Message.result(id, Message.tool(Tools.normalize(result)))
    emit(state, id, frame)
  rescue
    _ -> unencodable_reply(state, id)
  end

  defp unencodable_reply(state, id),
    do: emit(state, id, Message.error(id, -32603, "Tool result could not be encoded"))

  defp emit(%{closing: closing} = state, _id, _frame) when not is_nil(closing), do: state

  defp emit(state, id, frame) do
    if :queue.len(state.replies) < @max_queue do
      flush(%{state | replies: :queue.in({id, frame}, state.replies)})
    else
      close(state, {:error, :response_backlog})
    end
  end

  defp flush(%{busy_writer: true} = state), do: state

  defp flush(state) do
    case :queue.out(state.replies) do
      {{:value, {_id, frame}}, rest} ->
        send(state.writer, {:write, frame})
        %{state | replies: rest, busy_writer: true}

      {:empty, _} ->
        state
    end
  end

  defp close(%{closing: nil} = state, result) do
    Process.exit(state.reader, :kill)
    Process.exit(state.writer, :kill)

    if authorization = state.authorization do
      Process.cancel_timer(authorization.timer)
      Process.exit(authorization.pid, :kill)
      Process.demonitor(authorization.monitor, [:flush])
    end

    retained =
      Map.reject(state.retained, fn
        {_, %{kind: :stream}} ->
          true

        {_, %{kind: :observation} = entry} ->
          stop_observation(entry)
          true

        _ ->
          false
      end)

    %{state | closing: result, authorization: nil, retained: retained, replies: :queue.new()}
  end

  defp close(state, _result), do: state

  defp drop_dead_observation(state, monitor) do
    case Enum.find(state.retained, fn {_key, entry} ->
           match?(%{kind: :observation, monitor: ^monitor}, entry)
         end) do
      {key, entry} ->
        if is_reference(entry[:timer]), do: Process.cancel_timer(entry.timer)
        %{state | retained: Map.delete(state.retained, key)}

      nil ->
        state
    end
  end

  defp cleanup_unretained({:retain_observation, obs}), do: stop_observation(obs)
  defp cleanup_unretained(_other), do: :ok

  defp stop_observation(entry) when is_map(entry) do
    if is_reference(entry[:timer]), do: Process.cancel_timer(entry.timer)
    if is_reference(entry[:monitor]), do: Process.demonitor(entry.monitor, [:flush])

    if is_pid(entry[:pid]) do
      try do
        LibTmux.Observation.stop(entry.pid)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp stop_observation(_), do: :ok
end
