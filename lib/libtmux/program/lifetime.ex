defmodule LibTmux.Program.Lifetime do
  @moduledoc false

  alias LibTmux.{Deadline, Error}
  alias LibTmux.Program.Pane

  @capacity 16
  @supervisor LibTmux.Program.Supervisor

  @type lease :: {pid(), reference()}

  def child_spec(_arg), do: Task.Supervisor.child_spec(name: @supervisor, max_children: @capacity)

  def start(path, daemon, deadline, cleanup_timeout, launch) do
    creator = self()
    ticket = Process.alias([:reply])
    supervisor = Process.whereis(@supervisor)
    expired = failure(:program_timeout, :start, :no_write)

    try do
      request = fn ->
        reserve(supervisor, fn ->
          watch(supervisor, creator, daemon, ticket, path, deadline, cleanup_timeout, launch)
        end)
      end

      with {:ok, job} <- within(deadline, request, expired) do
        await(job, ticket, deadline, cleanup_timeout)
      end
    after
      Process.unalias(ticket)
    end
  end

  def listen({job, ticket}, deadline) do
    send(job, {ticket, :listen})

    receive do
      {^ticket, result} -> result
    after
      Deadline.remaining(deadline) -> failure(:program_timeout, :start, :no_write)
    end
  end

  def split({job, ticket}, pending), do: send(job, {ticket, :split, pending})

  def release({job, ticket}, deadline) do
    monitor = Process.monitor(job)
    send(job, {ticket, :release})
    expired = failure(:program_timeout, :owner_retirement, :acknowledged)

    receive do
      {:DOWN, ^monitor, :process, ^job, _} -> within(deadline, fn -> clear_slot(job) end, expired)
    after
      Deadline.remaining(deadline) ->
        Process.demonitor(monitor, [:flush])
        expired
    end
  end

  defp reserve(nil, _watch), do: failure(:program_owner_unavailable, :start, :no_write)

  defp reserve(supervisor, watch) do
    case Task.Supervisor.start_child(supervisor, watch) do
      {:ok, _} = started ->
        started

      {:error, :max_children} ->
        {:error,
         %Error{
           kind: :program_capacity,
           phase: :validation,
           certainty: :no_write,
           details: %{limit: @capacity}
         }}

      {:error, _reason} ->
        failure(:program_owner_unavailable, :start, :no_write)
    end
  catch
    :exit, _reason -> failure(:program_owner_unavailable, :start, :no_write)
  end

  defp await(job, ticket, deadline, cleanup_timeout) do
    monitor = Process.monitor(job)
    send(job, {ticket, :begin})

    try do
      receive do
        {^ticket, result} ->
          result

        {:DOWN, ^monitor, :process, ^job, _} ->
          failure(:program_owner_unavailable, :start, :unknown)
      after
        Deadline.remaining(deadline) + cleanup_timeout ->
          send(job, {ticket, :abort})
          failure(:program_timeout, :start, :unknown)
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp watch(supervisor, creator, daemon, ticket, path, deadline, cleanup_timeout, launch) do
    Process.flag(:trap_exit, true)
    monitors = %{Process.monitor(creator) => true, Process.monitor(daemon) => true}

    # The task supervisor may grant a request after its caller has timed out.
    # Only the caller can accept the grant and permit native work to start.
    receive do
      {^ticket, :begin} ->
        if Deadline.remaining(deadline) > 0 do
          work(supervisor, monitors, ticket, path, cleanup_timeout, launch)
        else
          send(ticket, {ticket, failure(:program_timeout, :start, :no_write)})
        end

      {:DOWN, lost, :process, _, _} when is_map_key(monitors, lost) ->
        :ok

      {:EXIT, ^supervisor, _} ->
        :ok
    after
      Deadline.remaining(deadline) ->
        send(ticket, {ticket, failure(:program_timeout, :start, :no_write)})
    end
  end

  defp work(supervisor, monitors, ticket, path, cleanup_timeout, launch) do
    job = self()
    lease = {job, ticket}

    {worker, monitor} =
      :erlang.spawn_opt(
        fn ->
          result = launch.(lease)
          send(job, {ticket, :result, result})
        end,
        [:link, :monitor]
      )

    starting = %{
      supervisor: supervisor,
      monitors: monitors,
      worker: worker,
      monitor: monitor,
      ticket: ticket,
      path: path
    }

    case starting(starting, nil) do
      {:result, result, pending} ->
        complete(ticket, supervisor, monitors, pending, result, cleanup_timeout)

      {:worker_exit, pending} ->
        retire(pending, cleanup_timeout)
        send(ticket, {ticket, failure(:program_owner_unavailable, :start, :unknown)})

      {:aborted, pending} ->
        retire(pending, cleanup_timeout)
    end
  end

  defp starting(state, pending) do
    %{supervisor: supervisor, worker: worker, monitor: monitor, ticket: ticket} = state
    monitors = state.monitors

    receive do
      {^ticket, :listen} ->
        with_listener(state, pending)

      {^ticket, :split, accepted} ->
        starting(state, accepted)

      {^ticket, :result, result} ->
        Process.demonitor(monitor, [:flush])
        {:result, result, pending}

      {:DOWN, ^monitor, :process, ^worker, _} ->
        {:worker_exit, pending}

      {:DOWN, lost, :process, _, _} when is_map_key(monitors, lost) ->
        abort(worker, monitor, ticket, pending)

      {:EXIT, ^supervisor, _} ->
        abort(worker, monitor, ticket, pending)

      {^ticket, :abort} ->
        abort(worker, monitor, ticket, pending)
    end
  end

  defp with_listener(state, pending) do
    options = [
      :binary,
      :local,
      ip: {:local, state.path},
      active: false,
      packet: :line,
      packet_size: 48,
      send_timeout: 50
    ]

    case :gen_tcp.listen(0, options) do
      {:ok, listener} ->
        try do
          send(state.worker, {state.ticket, {:ok, listener}})
          starting(state, pending)
        after
          :gen_tcp.close(listener)
          File.rm(state.path)
        end

      {:error, _reason} ->
        send(state.worker, {state.ticket, failure(:program_channel, :start, :no_write)})
        starting(state, pending)
    end
  end

  defp abort(worker, monitor, ticket, pending) do
    Process.exit(worker, :kill)
    drain(worker, monitor, ticket, pending)
  end

  defp drain(worker, monitor, ticket, pending) do
    receive do
      {^ticket, :split, accepted} -> drain(worker, monitor, ticket, accepted)
      {:DOWN, ^monitor, :process, ^worker, _} -> {:aborted, pending}
    end
  end

  defp complete(ticket, supervisor, monitors, pending, result, cleanup_timeout) do
    case result do
      {:ok, %{owner: owner}} ->
        monitors = Map.put(monitors, Process.monitor(owner), true)
        send(ticket, {ticket, result})
        retained(ticket, supervisor, monitors, pending, cleanup_timeout)

      {:error, %Error{details: %{handle: handle}}} ->
        send(ticket, {ticket, result})
        retained(ticket, supervisor, monitors, handle, cleanup_timeout)

      _ ->
        send(ticket, {ticket, result})
    end
  end

  defp retained(ticket, supervisor, monitors, pending, cleanup_timeout) do
    receive do
      {^ticket, :release} ->
        :ok

      {^ticket, :abort} ->
        retire(pending, cleanup_timeout)

      {:DOWN, lost, :process, _, _} when is_map_key(monitors, lost) ->
        retire(pending, cleanup_timeout)

      {:EXIT, ^supervisor, _} ->
        retire(pending, cleanup_timeout)
    end
  end

  defp retire(nil, _timeout), do: :ok
  defp retire(pending, timeout), do: Pane.remove_startup(pending, Deadline.new(timeout))

  defp clear_slot(job) do
    # A caller can receive DOWN before the supervisor removes its child.
    _ = Task.Supervisor.terminate_child(@supervisor, job)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp within(deadline, operation, expired) do
    if Deadline.remaining(deadline) == 0 do
      expired
    else
      task = Task.async(operation)

      case Task.yield(task, Deadline.remaining(deadline)) do
        {:ok, result} ->
          if Deadline.remaining(deadline) == 0, do: expired, else: result

        nil ->
          Task.shutdown(task, :brutal_kill)
          expired
      end
    end
  end

  defp failure(kind, phase, certainty),
    do: {:error, %Error{kind: kind, phase: phase, certainty: certainty}}
end
