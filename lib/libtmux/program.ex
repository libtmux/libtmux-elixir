defmodule LibTmux.Program do
  @moduledoc """
  Concept for running an owned application in a new tmux pane.

  This Linux probe uses a private server with tmux 3.8, a gated launcher and a
  private completion channel. It retains the application's wait status or
  terminating signal. A bounded final screen comes from the retained pane.

  Use the application and its pane within the scope of the owned server.
  The caller that starts a Program owns its handle and its private channel.
  """

  alias LibTmux.{Action, Command, Deadline, Error, Pane, ProcessIdentity, Ref, Server}
  alias LibTmux.Program.Owner
  alias LibTmux.Server.Daemon
  alias LibTmux.Transport.Native

  @open_ms 5_000
  @poll_ms 10
  @screen_limit 65_536
  @version ~S(#{version}:#{pid})
  @pane_state ~S(#{pane_id}:#{pane_pid}:#{pane_dead})
  @linux_socket 1
  @peer_credentials 17
  @credential_bytes 12

  @enforce_keys [:server, :pane, :owner, :pid, :launcher]
  defstruct [:server, :pane, :owner, :pid, :launcher]

  @typedoc "Handle for one application and its retained tmux pane."
  @opaque t :: %__MODULE__{
            server: Server.t(),
            pane: Ref.t(),
            owner: pid(),
            pid: pos_integer(),
            launcher: pos_integer()
          }

  @typedoc "Observed application exit or exec failure, plus separate screen evidence."
  @type result :: %{
          exit: {:status, 0..255} | {:signal, pos_integer()} | {:launch_failed, pos_integer()},
          cleanup: :retired,
          screen: binary() | {:error, Error.t()}
        }

  @doc """
  Splits an exact pane and starts literal argv in the new pane.

  Pass nonempty literal argv beginning with an absolute executable. The
  launcher establishes private observation before releasing the child.
  Startup acknowledges the fork. Await the result for exec and exit evidence.
  """
  @spec start(Server.t(), Ref.t(), nonempty_list(binary())) ::
          {:ok, t()} | {:error, Action.error()}
  def start(%Server{} = server, %Ref{entity: :pane} = target, argv) do
    deadline = Deadline.new(@open_ms)

    with :ok <- validate_argv(argv),
         {:ok, remaining} <- remaining(deadline, :validation),
         :ok <- Daemon.owns(server, remaining),
         :ok <- profile(server, target, deadline) do
      start_listener(server, target, argv, deadline)
    end
  end

  def start(%Server{}, %Ref{}, _argv),
    do: error(:invalid_program_target, :validation, :no_write)

  @doc """
  Writes literal bytes through the pane's terminal line discipline.

  The acknowledgement records the tmux action. Applications may interpret
  bytes according to their termios settings.
  """
  @spec send_text(t(), binary()) :: :ok | {:error, LibTmux.Action.error()}
  def send_text(%__MODULE__{} = program, bytes) do
    input(program, bytes, &Pane.send_text/4)
  end

  @doc "Sends supported named terminal keys to the application pane."
  @spec send_keys(t(), [String.t()]) :: :ok | {:error, LibTmux.Action.error()}
  def send_keys(%__MODULE__{} = program, keys) do
    input(program, keys, &Pane.send_keys/4)
  end

  @doc """
  Waits for application retirement and collects the final rendered screen.

  A timed-out wait sends no cancellation. Repeated waits read the retained
  exit evidence and reobserve the rendered screen. The screen is a separate
  result because capture can fail after the application's exit is known.
  """
  @spec await(t(), 1..600_000) :: {:ok, result()} | {:error, Error.t()}
  def await(%__MODULE__{} = program, timeout) when timeout in 1..600_000 do
    collect(program, Deadline.new(timeout), :await)
  end

  @doc """
  Requests termination through the private launcher, then waits for retirement.

  A natural exit can win the race with cancellation. The result retains the
  actual exit evidence in either case. A timeout can occur after a
  termination request has reached the launcher. Await the same handle
  for its result or retry cancellation within a new caller budget.
  """
  @spec cancel(t(), 1..600_000) :: {:ok, result()} | {:error, Error.t()}
  def cancel(%__MODULE__{} = program, timeout) when timeout in 1..600_000 do
    deadline = Deadline.new(timeout)

    case owner_call(program, {:cancel, deadline}, deadline, :cancel) do
      :ok -> collect(program, deadline, :cancel)
      {:error, %Error{}} = error -> error
      {:error, :timeout} -> error(:program_timeout, :cancel)
      {:error, reason} -> channel({:error, reason}, :cancel)
    end
  end

  defp validate_argv([executable | _] = argv)
       when is_binary(executable) and is_list(argv) and length(argv) <= 61 do
    if String.starts_with?(executable, "/") and
         Enum.all?(argv, &(is_binary(&1) and :binary.match(&1, <<0>>) == :nomatch)) and
         IO.iodata_length(argv) <= 16_000 do
      :ok
    else
      error(:invalid_program_argv, :validation, :no_write)
    end
  end

  defp validate_argv(_), do: error(:invalid_program_argv, :validation, :no_write)

  defp profile(server, target, deadline) do
    with {:ok, %{stdout: row}} <- command(server, "display-message", ["-p", @version], deadline),
         {:ok, pid} <- profile_pid(row),
         {:ok, instance} <- ProcessIdentity.read(pid) do
      Ref.validate(target, instance)
    end
  end

  defp profile_pid(row) do
    case :binary.split(row, ":") do
      ["3.8", pid] ->
        case Integer.parse(pid) do
          {pid, "\n"} when pid in 1..2_147_483_647 -> {:ok, pid}
          _ -> error(:identity_unavailable, :validation, :no_write)
        end

      [version, _pid] when version != "" ->
        error(:unsupported_program_profile, :validation, :no_write)

      _ ->
        error(:program_profile_unavailable, :validation, :no_write)
    end
  end

  defp start_listener(server, target, argv, deadline) do
    name = "p-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    path = Path.join(Path.dirname(server.socket), name)

    options = [
      :binary,
      :local,
      ip: {:local, path},
      active: false,
      packet: :line,
      packet_size: 48,
      send_timeout: 50
    ]

    case :gen_tcp.listen(0, options) do
      {:ok, listener} ->
        try do
          start_in_pane(server, target, argv, deadline, listener, path)
        after
          :gen_tcp.close(listener)
          File.rm(path)
        end

      {:error, _reason} ->
        error(:program_channel, :start, :no_write)
    end
  end

  defp start_in_pane(server, target, argv, deadline, listener, path) do
    with {:ok, remaining} <- remaining(deadline, :split),
         {:ok, %{outcome: :completed, value: %{id: pane_id}}} <-
           Pane.split(server, target,
             command: {:argv, [Native.executable(), "--program-pane", path | argv]},
             timeout: remaining
           ),
         {:ok, pane} <- Ref.new(:pane, pane_id, target.server_instance) do
      open_pane(server, pane, listener, deadline)
    end
  end

  defp open_pane(server, pane, listener, deadline) do
    result =
      with :ok <- setup(retain_screen(server, pane, deadline), :retain_screen),
           {:ok, remaining} <- remaining(deadline, :accept),
           {:ok, socket} <- channel(:gen_tcp.accept(listener, remaining), :accept) do
        case bind(server, pane, socket, deadline) do
          {:ok, _program} = result ->
            result

          {:error, _cause} = error ->
            :gen_tcp.close(socket)
            error
        end
      end

    case result do
      {:ok, _program} = result ->
        result

      {:error, %Error{} = cause} ->
        cleanup =
          with {:ok, remaining} <- remaining(deadline, :cleanup),
               {:ok, %{outcome: :completed}} <- Pane.kill(server, pane, timeout: remaining) do
            :pane_removed
          else
            {:error, removal_error} -> {:pane_removal_unproved, removal_error}
          end

        {:error,
         %{cause | details: Map.merge(cause.details, %{pane_id: pane.id, cleanup: cleanup})}}
    end
  end

  defp bind(server, pane, socket, deadline) do
    with {:ok, remaining} <- remaining(deadline, :authenticate),
         {:ok, frame} <- channel(:gen_tcp.recv(socket, 0, remaining), :authenticate),
         {:ok, launcher} <- launcher_pid(frame),
         :ok <- peer(socket, launcher),
         {:ok, %{stdout: identity}} <-
           setup(
             command(server, "display-message", ["-p", "-t", pane.id, @pane_state], deadline),
             :authenticate
           ),
         :ok <- validate_launcher(identity, pane.id, launcher),
         {:ok, owner, child} <-
           channel(Owner.attach(socket, self(), server.daemon, deadline), :release) do
      {:ok, %__MODULE__{server: server, pane: pane, owner: owner, pid: child, launcher: launcher}}
    end
  end

  defp launcher_pid(frame) do
    with <<"R ", launcher::binary>> <- frame,
         {launcher, "\n"} when launcher > 0 <- Integer.parse(launcher) do
      {:ok, launcher}
    else
      _ -> error(:program_launcher_unproved, :authenticate)
    end
  end

  defp validate_launcher(identity, pane, launcher) do
    if identity == "#{pane}:#{launcher}:0\n",
      do: :ok,
      else: error(:program_launcher_unproved, :authenticate)
  end

  defp setup({:error, %Error{} = cause}, phase),
    do: {:error, %{cause | details: Map.put(cause.details, :program_phase, phase)}}

  defp setup(result, _phase), do: result

  defp channel({:error, :timeout}, phase), do: error(:program_timeout, phase)

  defp channel({:error, {:launch_failed, errno}}, phase),
    do: {:error, %Error{kind: :program_launch_failed, phase: phase, details: %{errno: errno}}}

  defp channel({:error, reason}, phase),
    do: {:error, %Error{kind: :program_channel, phase: phase, details: %{reason: reason}}}

  defp channel(result, _phase), do: result

  defp peer(socket, launcher) do
    option = {:raw, @linux_socket, @peer_credentials, @credential_bytes}

    case :inet.getopts(socket, [option]) do
      {:ok,
       [{:raw, @linux_socket, @peer_credentials, <<^launcher::native-32, _::binary-size(8)>>}]} ->
        :ok

      _ ->
        error(:program_launcher_unproved, :authenticate)
    end
  end

  defp retain_screen(server, pane, deadline) do
    with {:ok, _} <-
           command(server, "set-option", ["-p", "-t", pane.id, "remain-on-exit", "on"], deadline),
         {:ok, _} <-
           command(
             server,
             "set-option",
             ["-p", "-t", pane.id, "remain-on-exit-format", ""],
             deadline
           ),
         do: :ok
  end

  defp input(program, value, send_input) do
    deadline = Deadline.new(@open_ms)

    with :ok <- running(program, deadline),
         {:ok, remaining} <- remaining(deadline, :input),
         {:ok, _result} <- send_input.(program.server, program.pane, value, timeout: remaining),
         do: :ok
  end

  defp running(program, deadline) do
    case owner_call(program, :result, deadline, :input) do
      :running ->
        current = "#{program.pane.id}:#{program.launcher}:0\n"

        case command(
               program.server,
               "display-message",
               ["-p", "-t", program.pane.id, @pane_state],
               deadline
             ) do
          {:ok, %{stdout: ^current}} -> :ok
          {:error, _error} = error -> error
          _ -> error(:program_pane_unavailable, :input, :no_write)
        end

      {:error, %Error{}} = error ->
        error

      {:error, _reason} ->
        error(:program_result_unproved, :input, :no_write)

      _ ->
        error(:program_finished, :input, :no_write)
    end
  end

  defp collect(program, deadline, phase) do
    case owner_call(program, :result, deadline, phase) do
      {:ok, exit} ->
        {:ok, %{exit: exit, cleanup: :retired, screen: screen(program, deadline)}}

      :running ->
        Process.sleep(min(@poll_ms, Deadline.remaining(deadline)))
        collect(program, deadline, phase)

      {:error, %Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        {:error, %Error{kind: :program_result_unproved, phase: phase, details: %{reason: reason}}}
    end
  end

  defp screen(program, deadline) do
    %__MODULE__{server: server, pane: pane} = program
    dead = "#{pane.id}::1\n"

    case command(server, "display-message", ["-p", "-t", pane.id, @pane_state], deadline) do
      {:ok, %{stdout: ^dead}} ->
        with {:ok, remaining} <- remaining(deadline, :capture),
             {:ok, %{value: screen}} <-
               Pane.capture(server, pane,
                 max_bytes: @screen_limit,
                 join_lines: true,
                 timeout: remaining
               ) do
          screen
        else
          {:error, %Action.CompletionError{}} -> error(:program_screen_unavailable, :capture)
          {:error, %Error{}} = error -> error
        end

      {:ok, %{stdout: row}} ->
        if String.starts_with?(row, pane.id <> ":") do
          Process.sleep(min(@poll_ms, Deadline.remaining(deadline)))
          screen(program, deadline)
        else
          error(:program_screen_unavailable, :capture)
        end

      {:error, _error} = error ->
        error
    end
  end

  defp owner_call(program, request, deadline, phase) do
    case Deadline.remaining(deadline) do
      0 -> error(:program_timeout, phase)
      remaining -> GenServer.call(program.owner, request, remaining)
    end
  catch
    :exit, {:timeout, _} -> error(:program_timeout, phase)
    :exit, _reason -> error(:program_result_unproved, phase)
  end

  defp command(server, name, args, deadline) do
    case Deadline.remaining(deadline) do
      0 ->
        error(:program_timeout, :command)

      _remaining ->
        Server.run(server, Command.new(name, args), deadline: deadline, max_total_bytes: 256)
    end
  end

  defp remaining(deadline, phase) do
    case Deadline.remaining(deadline) do
      0 -> error(:program_timeout, phase)
      remaining -> {:ok, remaining}
    end
  end

  defp error(kind, phase, certainty \\ :unknown),
    do: {:error, %Error{kind: kind, phase: phase, certainty: certainty}}
end
