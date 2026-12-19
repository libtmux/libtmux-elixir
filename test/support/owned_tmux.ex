defmodule LibTmux.Test.OwnedTmux do
  @moduledoc false
  # A private tmux server for one test, started and stopped through the
  # library's own Server.start/1 and Server.stop/2. It runs one `cat` pane in
  # the session `fixture`. The fixture process owns the server, so killing the
  # fixture retires the server too.

  use GenServer

  @call_ms 30_000

  alias LibTmux.{Command, Deadline, Error, Server}
  alias LibTmux.Test.{Processes, TmuxPath}
  alias LibTmux.Transport.OneShot

  def start_link(options), do: GenServer.start_link(__MODULE__, options)
  def info(fixture), do: GenServer.call(fixture, :info)

  def command(fixture, argv, options \\ []) do
    call_timeout =
      case Keyword.keyword?(options) and Keyword.get(options, :timeout) do
        timeout when is_integer(timeout) and timeout in 1..600_000 ->
          max(@call_ms, timeout + 1_000)

        _ ->
          @call_ms
      end

    case GenServer.call(fixture, {:command, argv, options}, call_timeout) do
      {:ok, reply} -> reply
      {:error, error} -> raise error
    end
  end

  def attach(fixture), do: GenServer.call(fixture, :attach, @call_ms)

  def send_control(fixture, pid, input),
    do: GenServer.call(fixture, {:send_control, pid, input}, @call_ms)

  def close(fixture) do
    GenServer.call(fixture, :close, @call_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> {:error, :not_running}
  end

  def alive?(fixture), do: GenServer.call(fixture, :alive)

  # ExUnit reads skip tags before setup. A supplied backport receipt always
  # goes through the selected test, where control verifies the actual daemon.
  def borrowed_control_skip(%Macro.Env{} = env) do
    with true <- may_run?(env),
         nil <- TmuxPath.backport_sha256(),
         executable when is_binary(executable) <- TmuxPath.available(),
         {:ok, server} <- Server.start(executable: executable) do
      try do
        borrowed_control_skip(server)
      after
        :ok = Server.stop(server)
      end
    else
      other -> skip_reason(other)
    end
  end

  def borrowed_control_skip(%Server{} = server) do
    skip_reason(Server.capabilities(server))
  end

  defp skip_reason(
         {:ok,
          %{
            daemon_version: version,
            borrowed_control: %{state: :unverified, evidence: :backport_required}
          }}
       ),
       do: "tmux #{version} requires a verified backport for borrowed control"

  defp skip_reason({:error, %Error{kind: :timeout} = error}), do: raise(error)
  defp skip_reason({:error, %Error{details: %{cleanup: :unknown}} = error}), do: raise(error)
  defp skip_reason(_), do: false

  # A file or module filter can rule out the probe at collection time.
  # ExUnit resolves individual test names and lines after the tests register.
  defp may_run?(%{module: module, file: file}) do
    options = ExUnit.configuration()
    tags = %{module: module, file: file, integration: true}

    includes =
      Enum.map(options[:include], fn
        {:location, {path, _lines}} -> {:location, path}
        {key, _} = filter when key in [:module, :file, :location] -> filter
        _ -> :integration
      end)

    !options[:dry_run] and ExUnit.Filters.eval(includes, [:integration], tags, []) == :ok
  end

  def watch_exit(info), do: watch_processes([info.server_pid, info.pane_pid])

  @doc "Names live processes so `await_exit/1` can wait for those exact processes."
  def watch_processes(pids) when is_list(pids) and pids != [],
    do: Enum.map(pids, &Processes.identity!/1)

  def await_exit(watched) do
    case Processes.await_exit(watched) do
      :ok -> :ok
      {:alive, pids} -> raise "owned processes did not exit: #{inspect(pids)}"
    end
  end

  @doc "Waits until tmux records the exit status or signal of a retained pane."
  def await_pane_exit(fixture, pane_id, milliseconds \\ 5000) do
    format = Processes.pane_exit_format()

    read = fn remaining ->
      {text, 0} =
        command(fixture, ["display-message", "-p", "-t", pane_id, format], timeout: remaining)

      text
    end

    Processes.await_pane_exit(info(fixture).server_identity, read, milliseconds)
  end

  @impl true
  def init(options) do
    executable = Keyword.get_lazy(options, :executable, &TmuxPath.executable/0)
    {:ok, server} = Server.start(executable: executable)

    {:ok, %{stdout: pane}} =
      Server.run(
        server,
        Command.new("new-session", [
          "-d",
          "-s",
          "fixture",
          "-P",
          "-F",
          ~S"#{pane_pid}",
          "/bin/cat",
          "--"
        ])
      )

    {:ok, %{stdout: pid}} = Server.run(server, Command.new("display-message", ["-p", ~S"#{pid}"]))
    server_pid = pid |> String.trim() |> String.to_integer()
    pane_pid = pane |> String.trim() |> String.to_integer()
    {:os_pid, helper_pid} = Port.info(:sys.get_state(server.daemon).port, :os_pid)
    server_identity = Processes.identity!(server_pid)
    pane_identity = Processes.identity!(pane_pid)

    {:ok,
     %{
       server: server,
       executable: executable,
       info: %{
         server: server,
         socket: server.socket,
         server_pid: server_pid,
         server_identity: server_identity,
         pane_pid: pane_pid,
         helper_pid: helper_pid
       },
       identities: [server_identity, pane_identity],
       clients: [],
       closed: nil
     }}
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, state.info, state}

  def handle_call({:command, argv, options}, _from, %{closed: nil} = state) do
    reply =
      try do
        opts =
          if Keyword.keyword?(options) do
            env = options |> Keyword.get(:env, clean_env()) |> TmuxPath.clean_env()

            options
            |> Keyword.put(:env, env)
            |> Keyword.put(:keep_tmux_context, false)
          else
            options
          end

        case OneShot.run(state.executable, ["-N", "-S", state.server.socket | argv], opts) do
          {:ok, result} -> {:ok, {result.stdout <> result.stderr, result.exit_status}}
          {:error, error} -> {:error, error}
        end
      rescue
        error in ArgumentError -> {:error, error}
      end

    {:reply, reply, state}
  end

  def handle_call(:attach, _from, %{closed: nil} = state) do
    {port, pid} = attach_client(state)
    client = {port, Processes.identity!(pid)}
    {:reply, %{pid: pid}, %{state | clients: [client | state.clients]}}
  end

  def handle_call({:send_control, pid, input}, _from, state) do
    accepted? =
      Enum.any?(state.clients, fn
        {port, {^pid, _instance}} -> Port.command(port, input, [:nosuspend])
        _ -> false
      end)

    {:reply, accepted?, state}
  rescue
    ArgumentError -> {:reply, false, state}
  end

  def handle_call(:alive, _from, %{closed: nil} = state),
    do: {:reply, Enum.all?(state.identities, &Processes.alive?/1), state}

  def handle_call(:close, _from, %{closed: nil} = state) do
    result = stop(state)
    {:reply, {:ok, result}, %{state | closed: result}}
  end

  def handle_call(:close, _from, state), do: {:reply, {:ok, state.closed}, state}

  @impl true
  def handle_info({port, _event}, state) when is_port(port), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{closed: nil} = state), do: stop(state)
  def terminate(_reason, _state), do: :ok

  defp stop(state) do
    clients = for {port, identity} <- state.clients, do: close_client(port, identity)
    stopped = Server.stop(state.server)

    still_running =
      case Processes.await_exit(state.identities) do
        :ok -> []
        {:alive, pids} -> pids
      end

    %{
      server_exited: stopped == :ok and state.info.server_pid not in still_running,
      pane_exited: state.info.pane_pid not in still_running,
      clients_exited: Enum.all?(clients, &(&1 == :ok))
    }
  end

  # A control client attached to the fixture session, held open on stdin.
  defp attach_client(state) do
    port =
      Port.open({:spawn_executable, state.executable}, [
        :binary,
        :exit_status,
        {:env,
         [
           {~c"TMUX", false},
           {~c"TMUX_PANE", false},
           {~c"LIBTMUX_SOCKET", false},
           {~c"LIBTMUX_SOCKET_PATH", false}
         ]},
        {:args,
         ["-N", "-C", "-S", state.server.socket, "attach-session", "-t", "$0", "-f"] ++
           ["no-output,ignore-size"]}
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    await_attached(port, "", System.monotonic_time(:millisecond) + 750)
    {port, pid}
  end

  defp await_attached(port, data, deadline) do
    receive do
      {^port, {:data, chunk}} ->
        data = data <> chunk

        cond do
          String.contains?(data, "\n%error ") -> raise "owned client attach failed"
          String.contains?(data, "\n%end ") -> :ok
          byte_size(data) > 65_536 -> raise "owned client startup exceeded byte limit"
          true -> await_attached(port, data, deadline)
        end

      {^port, {:exit_status, _status}} ->
        raise "owned client exited before attach acknowledgment"
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        raise "owned client did not acknowledge attachment"
    end
  end

  defp close_client(port, identity) do
    # An empty control line detaches the client. Keep the port open so tmux
    # can drain queued replies before the client exits.
    deadline = Deadline.new(750)
    request_detach(port, deadline)
    Processes.await_exit([identity], Deadline.remaining(deadline))
  after
    close_port(port)
  end

  defp request_detach(port, deadline) do
    remaining = Deadline.remaining(deadline)

    if remaining > 0 and not Port.command(port, "\n", [:nosuspend]) do
      receive do
      after
        min(remaining, 4) -> request_detach(port, deadline)
      end
    end
  rescue
    ArgumentError -> :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp clean_env, do: TmuxPath.clean_env()
end
