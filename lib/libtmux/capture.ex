defmodule LibTmux.Capture do
  @moduledoc """
  Builds a bounded one-shot observation of one existing Linux tmux server.

  Capture checks topology and OS server identity before and after field
  reads. Attempts share the original deadline and work budgets; `attempts`
  defaults to 2 and accepts 1–3. Only inconsistent topology or disappearing
  read targets retry. Decoding and coverage errors remain visible.

  Defaults: 1024 topology rows, 512 commands, 8 MiB total response bytes,
  64 KiB per response and 5000 ms. Exhausted capture-wide budgets return an
  error, never a partial success. Both topology scans count contextual linked rows.
  With no sessions, a second empty session listing and the same server
  identity establish an empty graph.

  Populated captures use one encoded listing per entity kind. One successful
  attempt uses 13 commands when the three free-form listings fit. After a listing
  exceeds the response ceiling and its client retires, capture splits pane
  listings into smaller ID ranges and can read a pane individually. Session
  and window listings fall back to individual reads. Every response consumes
  the original budgets, including duplicate linked rows and failed listings.
  Capture adds no control attachment. Hooks configured on list commands can
  still have effects; retries do not replay application mutations.
  """

  alias LibTmux.{Codec, Command, Deadline, Error, Format, Schema, Server, Snapshot}
  alias LibTmux.Capture.Row
  alias LibTmux.Server.Probe

  @typedoc """
  Capture-wide budgets shared by all attempts and reads.

  Each read uses the smaller of remaining `max_bytes` and `max_response_bytes`.
  That effective ceiling must fit OneShot's 16 MiB stdout limit. The shared
  deadline must have at most 600,000 ms remaining when OneShot validates a read.
  Invalid combinations raise `ArgumentError` before that command executes.
  """
  @type option ::
          {:timeout, pos_integer()}
          | {:deadline, Deadline.t()}
          | {:attempts, 1..3}
          | {:max_entities | :max_commands | :max_bytes | :max_response_bytes, pos_integer()}

  @typedoc "A retired oversized text listing and the batch and individual reads it triggered."
  @type fallback :: %{
          attempt: 1..3,
          entity: :session | :window | :pane,
          fields: [atom()],
          reason: :stdout_bytes | :total_bytes,
          response_limit: pos_integer(),
          bulk_command: pos_integer(),
          bulk_bytes: non_neg_integer(),
          batch_commands: non_neg_integer(),
          batch_bytes: non_neg_integer(),
          individual_commands: non_neg_integer(),
          individual_bytes: non_neg_integer()
        }

  @typedoc "Actual capture work across attempts and the fallback decisions in execution order."
  @type diagnostics :: %{
          commands: non_neg_integer(),
          bytes: non_neg_integer(),
          fallbacks: [fallback()]
        }
  @session_fields [:id, :attached_count]
  @window_fields [:width, :height, :zoomed]
  @link_fields [:session_id, :index, :window_id, :active]
  @pane_fields [:id, :window_id, :index, :active, :dead, :width, :height, :pid, :exit_status]
  @client_fields [:id, :session_id, :pid, :width, :height, :control_mode]
  @strings %{
    session: [:name],
    window: [:name, :layout],
    pane: [:current_command, :current_path, :title]
  }

  @doc """
  Performs bounded capture through an explicit server descriptor.

  See `t:option/0` for the composed work, response and remaining-deadline
  constraints inherited from `LibTmux.Transport.OneShot.run/3`.

  See the [worked example](first-task.html).
  """
  @spec fetch(Server.t(), [option()]) :: {:ok, Snapshot.t()} | {:error, Error.t()}
  def fetch(%Server{} = server, options \\ []) do
    {status, value, _state} = capture(server, options, nil)
    {status, value}
  end

  @doc false
  def fetch_with_diagnostics(%Server{} = server, options) do
    {status, value, state} = capture(server, options, [])

    {status, value,
     %{commands: state.commands, bytes: state.bytes, fallbacks: Enum.reverse(state.fallbacks)}}
  end

  defp capture(server, options, fallbacks) do
    if Keyword.has_key?(options, :deadline) and Keyword.has_key?(options, :timeout),
      do: raise(ArgumentError, "pass a deadline or timeout, not both")

    deadline =
      Keyword.get_lazy(options, :deadline, fn ->
        Deadline.new(Keyword.get(options, :timeout, 5000))
      end)

    options =
      Keyword.validate!(options, [
        :deadline,
        :timeout,
        attempts: 2,
        max_entities: 1024,
        max_commands: 512,
        max_bytes: 8_388_608,
        max_response_bytes: 65_536
      ])

    unless options[:attempts] in 1..3 and
             Enum.all?([:max_entities, :max_commands, :max_bytes, :max_response_bytes], fn key ->
               is_integer(options[key]) and options[key] > 0
             end),
           do:
             raise(
               ArgumentError,
               "capture budgets must be positive integers; attempts must be 1..3"
             )

    state = %{
      server: server,
      deadline: deadline,
      options: Map.new(options),
      commands: 0,
      bytes: 0,
      rows: 0,
      fallbacks: fallbacks
    }

    attempt(state, 1)
  end

  defp attempt(state, number) do
    try do
      started = System.monotonic_time(:millisecond)
      {instance, state} = identity(state)
      {before, state} = topology(state)
      {rows, state} = text_fields(before, state, number)
      {after_rows, state} = topology(state)
      {after_instance, state} = identity(state)

      if instance != after_instance or signature(before) != signature(after_rows),
        do: stop(state, :topology_changed)

      fields =
        Map.new(Schema.entities(), fn entity -> {entity, Map.keys(Schema.fields(entity))} end)

      case Snapshot.new(rows,
             server_instance: instance,
             captured_from: started,
             captured_until: System.monotonic_time(:millisecond),
             fields: fields,
             complete: Schema.entities()
           ) do
        {:ok, snapshot} ->
          if Deadline.remaining(state.deadline) == 0, do: stop(state, :timeout)
          {:ok, snapshot, state}

        {:error, error} ->
          throw({:capture_error, error, state})
      end
    catch
      {:capture_error, error, state} ->
        if retryable?(error) do
          if number < state.options.attempts and Deadline.remaining(state.deadline) > 0 do
            attempt(state, number + 1)
          else
            {:error,
             %Error{
               kind: :inconsistent_snapshot,
               phase: :capture,
               details: %{
                 attempts: number,
                 last_kind: error.kind,
                 commands: state.commands,
                 bytes: state.bytes
               }
             }, state}
          end
        else
          {:error, error, state}
        end
    end
  end

  defp retryable?(%Error{kind: kind})
       when kind in [
              :topology_changed,
              :inconsistent_snapshot,
              :conflicting_rows,
              :conflicting_link
            ],
       do: true

  defp retryable?(%Error{kind: :command_error, details: %{code: :not_found}}), do: true
  defp retryable?(_error), do: false

  defp topology(state) do
    {sessions, state} = list(state, "list-sessions", [], :session, @session_fields)
    topology(sessions, state)
  end

  # The other listings require a current target, and clients in the graph
  # belong to sessions.
  defp topology([], state),
    do: {%{session: [], window: [], window_link: [], pane: [], client: []}, state}

  defp topology(sessions, state) do
    formats =
      Enum.map(@link_fields, &format(:window_link, &1)) ++
        Enum.map(@window_fields, &format(:window, &1))

    {windows, state} = rows(state, "list-windows", ["-a"], Enum.join(formats, "\t"))

    {links_and_windows, state} =
      Enum.map_reduce(windows, state, fn line, acc ->
        fields =
          Enum.map(@link_fields, &{:window_link, &1}) ++ Enum.map(@window_fields, &{:window, &1})

        decoded = decode_row(acc, line, fields)
        link = Map.take(decoded, @link_fields)
        window = decoded |> Map.take(@window_fields) |> Map.put(:id, link.window_id)
        {{link, window}, acc}
      end)

    {panes, state} = list(state, "list-panes", ["-a"], :pane, @pane_fields)
    {clients, state} = list(state, "list-clients", [], :client, @client_fields)
    {links, windows} = Enum.unzip(links_and_windows)

    {%{session: sessions, window: windows, window_link: links, pane: panes, client: clients},
     state}
  end

  defp list(state, command, arguments, entity, fields) do
    expression = Enum.map_join(fields, "\t", &format(entity, &1))
    {lines, state} = rows(state, command, arguments, expression)

    {Enum.map(lines, &decode_row(state, &1, Enum.map(fields, fn field -> {entity, field} end))),
     state}
  end

  defp rows(state, command, arguments, expression) do
    {output, state} = read(state, command, arguments ++ ["-F", expression])

    lines =
      case output do
        "" ->
          []

        _ ->
          unless :binary.last(output) == 10, do: stop(state, :codec_error)
          output |> binary_part(0, byte_size(output) - 1) |> :binary.split("\n", [:global])
      end

    state = %{state | rows: state.rows + length(lines)}

    if state.rows > state.options.max_entities,
      do: stop(state, :resource_limit, %{reason: :entity_rows})

    {lines, state}
  end

  defp decode_row(state, line, fields) do
    values = :binary.split(line, "\t", [:global])
    unless length(values) == length(fields), do: stop(state, :codec_error, %{reason: :row_fields})

    Map.new(Enum.zip(fields, values), fn {{entity, field}, value} ->
      metadata = Schema.field(entity, field)
      {field, decode(state, value <> "\n", metadata, entity, field)}
    end)
  end

  defp decode(state, output, metadata, entity, field, encoding \\ :escaped_v1) do
    {type, options} =
      case metadata.type do
        {:id, :client} -> {:string, [encoding: encoding]}
        {:id, _} -> {:string, []}
        :string -> {:string, [encoding: encoding]}
        :nullable_integer -> {:integer, [min: 0, max: 2_147_483_647]}
        :integer -> {:integer, [min: 0, max: 2_147_483_647]}
        :boolean -> {:boolean, []}
      end

    result =
      if metadata.nullable and output == "\n",
        do: {:ok, nil},
        else: Codec.decode_field(output, type, options)

    case result do
      {:ok, value} ->
        unless Schema.valid_value?(metadata, value),
          do: stop(state, :invalid_field, %{entity: entity, field: field})

        value

      {:error, error} ->
        throw({:capture_error, %{error | path: [entity, field]}, state})
    end
  end

  defp format(entity, field) do
    metadata = Schema.field(entity, field)

    if metadata.type == :string or metadata.type == {:id, :client},
      do: Format.field(metadata.format),
      else: ~S"#{" <> metadata.format <> "}"
  end

  defp text_fields(%{session: []} = rows, state, _attempt), do: {rows, state}

  defp text_fields(rows, state, attempt) do
    Enum.reduce(@strings, {rows, state}, fn {entity, fields}, {rows, state} ->
      {by_id, state} =
        case list_text_fields(entity, fields, [], state, :other) do
          {:ok, by_id, state} ->
            {by_id, state}

          {:overflow, reason, failed_state} ->
            state = record_fallback(state, failed_state, attempt, entity, fields, reason)
            fallback_text_fields(rows[entity], entity, fields, state)
        end

      unless MapSet.new(Map.keys(by_id)) == MapSet.new(rows[entity], & &1.id),
        do: stop(state, :topology_changed)

      rows =
        Map.update!(
          rows,
          entity,
          &Enum.map(&1, fn row -> Map.merge(row, Map.fetch!(by_id, row.id)) end)
        )

      {rows, state}
    end)
  end

  defp record_fallback(%{fallbacks: nil}, failed_state, _attempt, _entity, _fields, _reason),
    do: failed_state

  defp record_fallback(state, failed_state, attempt, entity, fields, reason) do
    fallback = %{
      attempt: attempt,
      entity: entity,
      fields: fields,
      reason: reason,
      response_limit: response_limit(state),
      bulk_command: failed_state.commands,
      bulk_bytes: failed_state.bytes - state.bytes,
      batch_commands: 0,
      batch_bytes: 0,
      individual_commands: 0,
      individual_bytes: 0
    }

    %{failed_state | fallbacks: [fallback | state.fallbacks]}
  end

  defp list_text_fields(entity, fields, selection, state, source) do
    {command, arguments} =
      case entity do
        :session -> {"list-sessions", []}
        :window -> {"list-windows", ["-a"]}
        :pane -> {"list-panes", ["-a"]}
      end

    expression = Row.format(Enum.map([:id | fields], &Schema.field(entity, &1).format))
    {output, state} = read(state, command, arguments ++ selection ++ ["-F", expression], source)
    unless output == "" or :binary.last(output) == 10, do: stop(state, :codec_error)

    lines =
      if output == "",
        do: [],
        else: output |> binary_part(0, byte_size(output) - 1) |> :binary.split("\n", [:global])

    by_id =
      Enum.reduce(lines, %{}, fn line, found ->
        decoded = decode_text_fields(line <> "\n", entity, [:id | fields], state)
        {id, values} = Map.pop!(decoded, :id)
        if Map.has_key?(found, id) and found[id] != values, do: stop(state, :conflicting_rows)
        Map.put(found, id, values)
      end)

    {:ok, by_id, state}
  catch
    {:capture_error,
     %Error{
       kind: :resource_limit,
       phase: :capture,
       details: %{reason: reason, cleanup: :retired}
     }, state}
    when reason in [:stdout_bytes, :total_bytes] ->
      {:overflow, reason, state}
  end

  defp fallback_text_fields(rows, entity, fields, state) do
    ids = rows |> Enum.map(& &1.id) |> Enum.uniq()

    case entity do
      :pane -> split_pane_text_fields(Enum.sort(ids), fields, state)
      _ -> individual_text_fields(ids, entity, fields, state)
    end
  end

  defp split_pane_text_fields(ids, fields, state) when length(ids) <= 2,
    do: individual_text_fields(ids, :pane, fields, state)

  defp split_pane_text_fields(ids, fields, state) do
    {left, right} = Enum.split(ids, div(length(ids), 2))
    {left_values, state} = pane_text_batch(left, fields, state)
    {right_values, state} = pane_text_batch(right, fields, state)
    {Map.merge(left_values, right_values), state}
  end

  defp pane_text_batch([id], fields, state),
    do: individual_text_fields([id], :pane, fields, state)

  defp pane_text_batch([first | _] = ids, fields, state) do
    # tmux compares these ASCII IDs as strings, matching the order of the split.
    last = List.last(ids)
    filter = ~S"#{&&:#{>=:#{pane_id}," <> first <> ~S"},#{<=:#{pane_id}," <> last <> "}}"

    case list_text_fields(:pane, fields, ["-f", filter], state, :batch) do
      {:ok, values, state} ->
        unless MapSet.new(Map.keys(values)) == MapSet.new(ids), do: stop(state, :topology_changed)
        {values, state}

      {:overflow, _reason, state} ->
        split_pane_text_fields(ids, fields, state)
    end
  end

  defp individual_text_fields(ids, entity, fields, state) do
    expression = Row.format(Enum.map(fields, &Schema.field(entity, &1).format))

    {values, state} =
      Enum.map_reduce(ids, state, fn id, state ->
        {output, state} =
          read(state, "display-message", ["-p", "-t", id, expression], :individual)

        {{id, decode_text_fields(output, entity, fields, state)}, state}
      end)

    {Map.new(values), state}
  end

  defp decode_text_fields(output, entity, fields, state) do
    case Row.decode(output, length(fields), max_bytes: state.options.max_response_bytes) do
      {:ok, values} ->
        Map.new(Enum.zip(fields, values), fn {field, value} ->
          {field, decode(state, value <> "\n", Schema.field(entity, field), entity, field, :raw)}
        end)

      {:error, error} ->
        path =
          case error.path do
            [index] -> [entity, Enum.at(fields, index)]
            _ -> [entity]
          end

        throw({:capture_error, %{error | path: path}, state})
    end
  end

  defp signature(rows) do
    %{
      sessions: rows.session |> Enum.map(& &1.id) |> MapSet.new(),
      links:
        rows.window_link |> Enum.map(&{&1.session_id, &1.index, &1.window_id}) |> MapSet.new(),
      panes: rows.pane |> Enum.map(&{&1.id, &1.window_id}) |> MapSet.new(),
      clients: rows.client |> Enum.map(&{&1.id, &1.session_id}) |> MapSet.new()
    }
  end

  defp identity(state) do
    {output, state} = read_command(state, Probe.command(~S"#{pid}"), :other)

    case Codec.decode_field(output, :integer, min: 1, max: 2_147_483_647) do
      {:ok, pid} ->
        case LibTmux.ProcessIdentity.read(pid) do
          {:ok, token} -> {token, state}
          {:error, _error} -> stop(state, :identity_unavailable)
        end

      {:error, error} ->
        throw({:capture_error, error, state})
    end
  end

  defp response_limit(state),
    do: min(state.options.max_bytes - state.bytes, state.options.max_response_bytes)

  defp read(state, command, arguments, source \\ :other),
    do: read_command(state, Command.new(command, arguments), source)

  defp read_command(state, command, source) do
    if state.commands >= state.options.max_commands,
      do: stop(state, :resource_limit, %{reason: :commands})

    limit = response_limit(state)
    if limit <= 0, do: stop(state, :resource_limit, %{reason: :bytes})
    state = %{state | commands: state.commands + 1}

    result =
      Server.run(state.server, command,
        deadline: state.deadline,
        max_stdout_bytes: limit,
        max_stderr_bytes: min(limit, 65_536),
        max_total_bytes: limit
      )

    data =
      case result do
        {:ok, data} -> data
        {:error, error} -> error.details
      end

    bytes = byte_size(Map.get(data, :stdout, "")) + byte_size(Map.get(data, :stderr, ""))
    state = record_read(%{state | bytes: state.bytes + bytes}, source, bytes)

    if state.bytes > state.options.max_bytes, do: stop(state, :resource_limit, %{reason: :bytes})

    case result do
      {:ok, result} ->
        {result.stdout, state}

      {:error, error} ->
        throw({:capture_error, error, state})
    end
  end

  defp record_read(%{fallbacks: [fallback | earlier]} = state, :batch, bytes) do
    fallback = %{
      fallback
      | batch_commands: fallback.batch_commands + 1,
        batch_bytes: fallback.batch_bytes + bytes
    }

    %{state | fallbacks: [fallback | earlier]}
  end

  defp record_read(%{fallbacks: [fallback | earlier]} = state, :individual, bytes) do
    fallback = %{
      fallback
      | individual_commands: fallback.individual_commands + 1,
        individual_bytes: fallback.individual_bytes + bytes
    }

    %{state | fallbacks: [fallback | earlier]}
  end

  defp record_read(state, _source, _bytes), do: state

  defp stop(state, kind, details \\ %{}),
    do:
      throw(
        {:capture_error,
         %Error{
           kind: kind,
           phase: :capture,
           details: Map.merge(%{commands: state.commands, bytes: state.bytes}, details)
         }, state}
      )
end
