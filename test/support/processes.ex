defmodule LibTmux.Test.Processes do
  @moduledoc false
  # A test names a process by its start time and polls /proc until that exact
  # process is gone. A reused PID has another start time and counts as gone.

  alias LibTmux.{Deadline, ProcessIdentity}

  @doc "Names a live process, or raises when `pid` is not one."
  def identity!(pid) do
    {:ok, instance} = ProcessIdentity.read(pid)
    {pid, instance}
  end

  @doc "Whether the process the identity names is still running."
  def alive?({pid, instance}), do: ProcessIdentity.read(pid) == {:ok, instance}

  @doc "Waits until every named process has exited, or returns the ones still alive."
  def await_exit(identities, milliseconds \\ 750) do
    deadline = System.monotonic_time(:millisecond) + milliseconds
    await(identities, deadline, 1)
  end

  @pane_exit ~S"#{pane_dead}|#{pane_dead_status}|#{pane_dead_signal}"

  @doc "The tmux format that `await_pane_exit/3` reads for a pane."
  def pane_exit_format, do: @pane_exit

  @doc """
  Waits until tmux records the exit status or signal of a retained pane.

  `server` is a `{pid, instance}` identity from `identity!/1` or a live PID.
  `read` is a 1-arity function taking the remaining wait budget in milliseconds
  and returning the pane's `pane_exit_format/0` text. Raises when the wait
  expires or the server process exits before recording the pane's exit.
  """
  def await_pane_exit(server, read, milliseconds \\ 5000)

  def await_pane_exit({_pid, _instance} = server, read, milliseconds)
      when is_function(read, 1) and is_integer(milliseconds) and milliseconds > 0 do
    now = System.monotonic_time(:millisecond)
    await_pane_exit(server, read, now + milliseconds, 1, nil, nil)
  end

  def await_pane_exit(server_pid, read, milliseconds) when is_integer(server_pid) do
    await_pane_exit(identity!(server_pid), read, milliseconds)
  end

  @doc "Waits until the process is stopped by a signal, or returns `{:running, state}`."
  def await_stopped(pid, milliseconds \\ 750) do
    deadline = System.monotonic_time(:millisecond) + milliseconds
    await_state(pid, deadline, 1)
  end

  @doc "Builds the fixture that keeps a pidfd open for an owned native client."
  def build_pidfd_signal! do
    name = "pidfd-signal-#{System.unique_integer([:positive])}"
    path = Path.join(System.fetch_env!("TMUX_TMPDIR"), name)
    source = Path.join(__DIR__, "pidfd_signal.c")
    cc = System.get_env("CC", "cc")

    case System.cmd(cc, ["-std=c11", "-Wall", "-Wextra", "-Werror", "-o", path, source],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> path
      {output, status} -> raise "pidfd fixture compiler exited #{status}\n#{output}"
    end
  end

  @doc "Takes a pidfd before the native client can enter the queued reply observation."
  def watch_native(helper, client, signal) do
    helper = identity!(helper)
    client = identity!(client)
    {client_pid, _instance} = client

    ready = %{
      "kind" => "ready",
      "helper_pid" => elem(helper, 0),
      "helper_sha256" => sha256(elem(helper, 0)),
      "client_pid" => elem(client, 0),
      "client_sha256" => sha256(elem(client, 0))
    }

    port =
      Port.open({:spawn_executable, signal}, [
        :binary,
        :exit_status,
        {:args, [Integer.to_string(client_pid)]}
      ])

    try do
      receive do
        {^port, {:data, "R"}} ->
          unless alive?(client), do: raise("native client changed while opening its pidfd")

        {^port, {:exit_status, status}} ->
          raise "pidfd fixture could not watch client #{client_pid}, exit #{status}"
      after
        1000 -> raise "pidfd fixture did not report readiness for client #{client_pid}"
      end

      %{helper: helper, client: client, ready: ready, signal: port}
    rescue
      error ->
        if Port.info(port), do: Port.close(port)
        reraise error, __STACKTRACE__
    end
  end

  @doc "Sends TERM through the retained pidfd and measures native retirement."
  def terminate_native(%{helper: helper, client: client, signal: port}, deadline, observed_at) do
    started = System.monotonic_time(:microsecond)
    {client_pid, _instance} = client

    if Deadline.remaining(deadline) == 0 do
      raise "signal deadline expired before TERM request for client #{client_pid}"
    end

    unless Port.command(port, "T", [:nosuspend]),
      do: raise("could not request TERM for client #{client_pid}")

    outcome =
      receive do
        {^port, {:exit_status, 0}} -> "delivered"
        {^port, {:exit_status, 3}} -> "retired"
        {^port, {:exit_status, status}} -> raise "pidfd for client #{client_pid} exited #{status}"
      after
        Deadline.remaining(deadline) ->
          raise "pidfd fixture did not confirm TERM for #{client_pid}"
      end

    dispatched_at = System.monotonic_time(:microsecond)

    case await_exit([helper, client], 750) do
      :ok ->
        retired_at = System.monotonic_time(:microsecond)

        %{
          "kind" => "exited",
          "signal" => outcome,
          "client_pid" => client_pid,
          "helper_pid" => elem(helper, 0),
          "observed_to_request_us" => started - observed_at,
          "dispatch_observed_us" => dispatched_at - started,
          "milliseconds" => (retired_at - started) / 1000
        }

      {:alive, pids} ->
        raise "owned client/helper did not exit within 750ms: #{inspect(pids)}"
    end
  end

  defp await_state(pid, deadline, delay) do
    state = state(pid)

    cond do
      state == "T" ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:running, state}

      true ->
        receive do
        after
          delay -> await_state(pid, deadline, min(delay * 2, 16))
        end
    end
  end

  # The state letter follows the command name, which is parenthesised and may
  # itself contain parentheses.
  defp state(pid) do
    stat = File.read!("/proc/#{pid}/stat")
    [_, letter] = Regex.run(~r/^.*\) (.)/s, stat)
    letter
  end

  defp sha256(pid),
    do: :sha256 |> :crypto.hash(File.read!("/proc/#{pid}/exe")) |> Base.encode16(case: :lower)

  # tmux builds before 3.6 linked with libutempter can drop a closing pane's
  # SIGCHLD while the utempter helper runs (fixed upstream in fa5f3cef). tmux
  # then retains the pane with no status or signal and skips pane-died. Checking
  # alive?/1 narrows (without eliminating) the PID-reuse window before signalling
  # our private owned server; nudges wait for a 20 ms grace period and repeat
  # at most every 50 ms.
  @nudge_grace_ms 20
  @nudge_interval_ms 50

  defp await_pane_exit(
         {server_pid, _instance} = server,
         read,
         deadline,
         delay,
         dead_since,
         last_nudge
       ) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      raise "tmux did not record the pane's exit before deadline"
    end

    case read.(remaining) |> String.trim_trailing("\n") |> String.split("|") do
      ["1", status, signal] when status != "" or signal != "" ->
        :ok

      state ->
        now = System.monotonic_time(:millisecond)

        if now >= deadline,
          do: raise("tmux did not record the pane's exit: #{inspect(state)}")

        {dead_since, last_nudge} =
          if match?(["1" | _], state) do
            since = dead_since || now

            if now - since >= @nudge_grace_ms and
                 (is_nil(last_nudge) or now - last_nudge >= @nudge_interval_ms) do
              nudge_sigchld(server, server_pid)
              {since, now}
            else
              {since, last_nudge}
            end
          else
            {nil, last_nudge}
          end

        receive do
        after
          min(delay, max(deadline - now, 0)) ->
            await_pane_exit(server, read, deadline, min(delay * 2, 16), dead_since, last_nudge)
        end
    end
  end

  defp nudge_sigchld(server, server_pid) do
    unless alive?(server),
      do: raise("tmux server #{server_pid} exited before recording the pane's exit")

    case System.cmd("kill", ["-CHLD", Integer.to_string(server_pid)], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, status} ->
        if alive?(server) do
          raise "failed to send SIGCHLD to tmux server #{server_pid} (#{status}): #{output}"
        else
          raise "tmux server #{server_pid} exited before recording the pane's exit"
        end
    end
  end

  defp await(identities, deadline, delay) do
    case Enum.filter(identities, &alive?/1) do
      [] ->
        :ok

      alive ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:alive, Enum.map(alive, &elem(&1, 0))}
        else
          receive do
          after
            delay -> await(alive, deadline, min(delay * 2, 16))
          end
        end
    end
  end
end
