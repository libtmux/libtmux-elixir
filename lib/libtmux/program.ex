defmodule LibTmux.Program do
  @moduledoc """
  Runs an owned application in a new tmux pane.

  This Linux-only API uses a private server on a known tmux release from 3.8
  (`3.8`, `3.8a` or `3.8b`; unlisted releases return `unsupported_version`),
  a gated launcher and a private completion channel. There is no Windows or
  ConPTY support. It retains the application's wait status or terminating
  signal. A bounded final screen comes from the retained pane.

  Use the application and its pane within the scope of the owned server.
  The caller that starts a Program owns its handle and its private channel.
  """

  alias LibTmux.{Action, Capabilities, Deadline, Error, Options, ProcessIdentity, Ref, Server}
  alias LibTmux.Program.{Lifetime, Owner, Pane}
  alias LibTmux.Server.Daemon

  @open_ms 5_000
  @cleanup_ms 2_000
  @start_defaults [timeout: @open_ms, axis: :vertical, size: nil, cwd: nil, env: %{}]
  @run_defaults [cleanup_timeout: @cleanup_ms] ++ @start_defaults
  @claim "program-owned"
  # Each claim that lists a function of this module.
  @claims ~w(program-argv program-owned)
  # Linux AF_UNIX socket level, SO_PEERCRED option, and sizeof(struct ucred).
  @af_unix 1
  @so_peercred 17
  @ucred_bytes 12

  @enforce_keys [:server, :pane, :owner, :pid, :launcher, :generation, :lease, :daemon_witness]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  defmodule Startup do
    @moduledoc false
    @enforce_keys [
      :server,
      :pane,
      :launcher,
      :channel,
      :generation,
      :launcher_instance,
      :lease,
      :daemon_witness
    ]
    @derive {Inspect, only: []}
    defstruct @enforce_keys
  end

  @typedoc "Recovery handle for a split that was acknowledged before startup failed."
  @opaque startup :: %Startup{
            server: Server.t(),
            pane: Ref.t(),
            launcher: pos_integer(),
            channel: String.t(),
            generation: String.t(),
            launcher_instance: String.t() | nil,
            lease: Lifetime.lease(),
            daemon_witness: Capabilities.daemon_witness()
          }

  @typedoc "Handle for one application and its retained tmux pane."
  @opaque t :: %__MODULE__{
            server: Server.t(),
            pane: Ref.t(),
            owner: pid(),
            pid: pos_integer(),
            launcher: pos_integer(),
            generation: String.t(),
            lease: Lifetime.lease(),
            daemon_witness: Capabilities.daemon_witness()
          }

  @typedoc """
  Observed application exit or exec failure, plus separate screen evidence.

  `:exit` is the program's own wait status. The launcher ends a program
  that is still running 120 seconds after it started, with SIGTERM and,
  250 ms later, SIGKILL. That end reads as `{:signal, 15}` or
  `{:signal, 9}`, the same as a signal from any other sender.

  `:screen` holds the pane's visible rows once the program has ended, captured
  with `capture-pane -p -J -S 0 -E -`, at most 65,536 bytes. Wrapped rows are
  joined, SGR/CSI/OSC/DCS sequences are stripped or omitted, invalid UTF-8
  bytes become U+FFFD, wide CJK glyphs emit once, and non-wrapped rows end with
  `\n`. See
  [screen encoding and VT fidelity](owned-program-concept.html#screen-encoding-and-vt-fidelity).
  A larger screen is `{:error, error}` with `kind: :resource_limit`, never a
  shortened one, and `:history` is then `:unavailable`. The history rows are
  not returned; `:history` counts those tmux retains and has discarded.

  The end of the output can be missing from `:screen` when the program
  exits right after writing it. `:exit` stays exact.
  """
  @type result :: %{
          optional(:pane_cleanup) => :removed,
          exit: {:status, 0..255} | {:signal, pos_integer()} | {:launch_failed, pos_integer()},
          cleanup: :retired,
          screen: binary() | {:error, Error.t()},
          history: %{retained: non_neg_integer(), discarded: non_neg_integer()} | :unavailable
        }

  @doc "Returns the native capability IDs required by the owned program launcher."
  @spec required_primitives() :: [String.t()]
  def required_primitives, do: Capabilities.claim(@claim)["primitives"]

  @doc """
  Checks the owned daemon and an exact pane reference before launch.

  The report is bound to the observed daemon incarnation. Admission
  requires each entry in `required_primitives/0` and a
  [known release](capabilities.html#known-releases) from tmux 3.8 (`3.8`,
  `3.8a` or `3.8b`). Unlisted releases, including newer ones, return
  `unsupported_version`.

  Below 3.8 this function, `start/4` and `run/4` return
  `unsupported_program_profile` before a pane or socket exists. Its details
  hold the unmet `:claims`, the `:observed` and `:required` releases and a
  `:remedy`.
  """
  @spec capabilities(Server.t(), Ref.t(), 1..600_000) ::
          {:ok, Capabilities.t()} | {:error, Error.t()}
  def capabilities(server, target, timeout \\ @open_ms)

  def capabilities(%Server{} = server, %Ref{entity: :pane} = target, timeout)
      when timeout in 1..600_000 do
    admit(server, target, Deadline.new(timeout))
  end

  def capabilities(%Server{}, %Ref{entity: :pane}, _timeout),
    do: error(:invalid_argument, :validation, :no_write)

  def capabilities(%Server{}, %Ref{}, _timeout),
    do: error(:invalid_program_target, :validation, :no_write)

  @typedoc """
  Startup budget, split geometry, and absolute working directory or
  environment overrides. The environment otherwise comes from tmux.

  `:env` takes up to 16 overrides. A name is 1 to 128 bytes of letters,
  digits and `_` and does not start with a digit. A value is at most 1,024
  bytes without NUL. The overrides reach the launcher on its private socket.
  The argv is visible in the process list and in tmux's
  `\#{pane_start_command}`; the overrides are in neither.
  """
  @type option ::
          {:timeout, 1..600_000}
          | {:axis, :vertical | :horizontal}
          | {:size, nil | {:cells, 1..32_767} | {:percent, 1..99}}
          | {:cwd, binary() | nil}
          | {:env, %{String.t() => binary()}}

  @doc """
  Splits an exact pane and starts literal argv in the new pane.

  Pass nonempty literal argv beginning with an absolute executable. The
  launcher establishes private observation before releasing the child.
  Startup acknowledges the fork. Await the result for exec and exit evidence.
  The default startup budget is 5,000 ms. After an acknowledged split,
  failed startup has a separate 2,000 ms pane-removal budget.
  Starting, active and retained programs share 16 slots per application.
  Closing a handle frees its slot once its pane is known to be gone or
  replaced.

  The argv has at most 59 entries, without NUL. The split command that
  carries it must fit one tmux client message of 16,364 bytes, where each
  byte of argv and `:cwd` takes four: about 3,800 bytes for both. A started
  program has 120 seconds to run; `t:result/0` describes how it ends then.
  """
  @spec start(Server.t(), Ref.t(), nonempty_list(binary()), [option()]) ::
          {:ok, t()} | {:error, Action.error()}
  def start(server, target, argv, options \\ [])

  def start(%Server{} = server, %Ref{entity: :pane} = target, argv, options) do
    entered = System.monotonic_time(:millisecond)

    with {:ok, options} <- validate_options(options, @start_defaults) do
      launch(server, target, argv, options, Deadline.new(options[:timeout], now: entered))
    end
  end

  def start(%Server{}, %Ref{}, _argv, _options),
    do: error(:invalid_program_target, :validation, :no_write)

  @doc """
  Starts an owned application, waits for its result and removes its pane.

  The `:timeout` option defaults to 5,000 ms and covers startup, the
  application wait and final screen capture. A program that runs longer
  needs a larger one, up to the launcher's 120-second lifetime.
  The optional cleanup budget defaults to 2,000 ms and covers cancellation,
  verified application retirement and pane removal. A timed-out run keeps
  its primary error and includes the cleanup result in its details. If
  cleanup is incomplete, the error also retains the accepted handle. If
  another client replaced the pane, a finished program's result is in the
  details of the error that `close/2` describes.
  """
  @spec run(Server.t(), Ref.t(), nonempty_list(binary()), [
          option() | {:cleanup_timeout, 1..600_000}
        ]) ::
          {:ok, result()} | {:error, Action.error()}
  def run(server, target, argv, options \\ [])

  def run(%Server{} = server, %Ref{entity: :pane} = target, argv, options) do
    entered = System.monotonic_time(:millisecond)

    with {:ok, options} <- validate_options(options, @run_defaults),
         deadline = Deadline.new(options[:timeout], now: entered),
         {:ok, program} <- launch(server, target, argv, options, deadline) do
      case collect(program, deadline, :run) do
        {:ok, result} ->
          remove(program, result, Deadline.new(options[:cleanup_timeout]))

        {:error, %Error{} = primary} ->
          cleanup = close(program, options[:cleanup_timeout])
          details = Map.put(primary.details, :cleanup, cleanup)

          details =
            if cleanup_finished?(cleanup), do: details, else: Map.put(details, :handle, program)

          {:error, %{primary | details: details}}
      end
    end
  end

  def run(%Server{}, %Ref{}, _argv, _options),
    do: error(:invalid_program_target, :validation, :no_write)

  @doc """
  Cancels or joins the application and removes the accepted pane.

  This operation consumes the handle and frees its slot after removal. It
  does the same when tmux shows that another client respawned or emptied the
  pane. That pane is left in place, and the error is
  `:program_pane_unavailable` with the application result and
  `pane_cleanup: :replaced` in its details. A pane ends with its tmux server,
  so closing after the server has ended reports `pane_cleanup: :removed`.

  If the exit was lost, the error is `:program_result_unproved`. Its details
  hold `cleanup: :retired` when the launcher proved that the processes are
  gone and a `:reason` otherwise, with the same `:pane_cleanup`. Closing a
  consumed handle again returns this error with empty details.

  If neither can be proved, the program keeps its slot, and the error keeps
  the observed application result and the handle for recovery. Pass the
  startup handle in a failed start's details to retry removal without
  inferring an exit.
  """
  @spec close(t() | startup(), 1..600_000) ::
          {:ok, result() | %{pane_cleanup: :removed, application: :unproved}}
          | {:error, Error.t()}
  def close(%__MODULE__{} = program, timeout) when timeout in 1..600_000 do
    deadline = Deadline.new(timeout)

    case cancel_deadline(program, deadline) do
      {:ok, result} ->
        remove(program, result, deadline)

      # The launcher is gone and the program's exit is lost with it. Without
      # details the handle is consumed or its owner is gone.
      {:error, %Error{kind: :program_result_unproved, details: details} = error}
      when details != %{} ->
        close_unproved(program, error, deadline)

      {:error, %Error{kind: :program_timeout} = error} ->
        {:error, %{error | details: Map.put(error.details, :handle, program)}}

      {:error, _} = error ->
        error
    end
  end

  def close(%Startup{} = pending, timeout) when timeout in 1..600_000 do
    deadline = Deadline.new(timeout)

    case Pane.remove_startup(pending, deadline) do
      {:ok, _} ->
        finish_close(pending.lease, nil, %{application: :unproved}, :removed, deadline)

      {:error, %Error{} = error} ->
        {:error, %{error | details: Map.put(error.details, :handle, pending)}}
    end
  end

  @doc """
  Writes literal bytes through the pane's terminal line discipline.

  The acknowledgement records the tmux action. Applications may interpret
  bytes according to their termios settings.
  """
  @spec send_text(t(), binary()) :: :ok | {:error, LibTmux.Action.error()}
  def send_text(%__MODULE__{} = program, bytes) do
    input(program, :send_text, bytes)
  end

  @doc "Sends supported named terminal keys to the application pane."
  @spec send_keys(t(), [String.t()]) :: :ok | {:error, LibTmux.Action.error()}
  def send_keys(%__MODULE__{} = program, keys) do
    input(program, :send_keys, keys)
  end

  @doc """
  Reads the current rendered screen of this application pane.

  The result excludes retained history and is capped at 65,536 bytes. Its
  counters describe how many history rows tmux retains and how many it has
  discarded. See
  [screen encoding and VT fidelity](owned-program-concept.html#screen-encoding-and-vt-fidelity).
  """
  @spec screen(t(), 1..600_000) ::
          {:ok,
           %{
             screen: binary(),
             history: %{retained: non_neg_integer(), discarded: non_neg_integer()}
           }}
          | {:error, Error.t()}
  def screen(program, timeout \\ @open_ms)

  def screen(%__MODULE__{} = program, timeout) when timeout in 1..600_000 do
    with {:ok, screen, history} <- Pane.capture_current(program, Deadline.new(timeout)),
         do: {:ok, %{screen: screen, history: history}}
  end

  @doc """
  Waits for application retirement and collects the final rendered screen.

  Concurrent callers can wait on the same handle, each with its own timeout.
  A timed-out wait sends no cancellation. Each caller reads the retained
  exit evidence and observes the rendered screen within its remaining
  budget. Capture can fail after the application's exit is known.

  The launcher ends a program 120 seconds after it started, so a longer
  timeout returns that end as a signal. See `t:result/0`.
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
    cancel_deadline(program, Deadline.new(timeout))
  end

  defp cancel_deadline(program, deadline) do
    with :ok <- owner_call(program, {:cancel, deadline}, deadline, :cancel),
         do: collect(program, deadline, :cancel)
  end

  defp validate_options(options, defaults) do
    with {:ok, options} <- Options.unique_validate(options, defaults),
         {:ok, _} <- Options.timeout(options[:timeout]),
         {:ok, _} <- Options.timeout(Keyword.get(options, :cleanup_timeout, @cleanup_ms)) do
      {:ok, options}
    else
      _ -> error(:invalid_program_options, :validation, :no_write)
    end
  end

  defp launch(server, target, argv, options, deadline) do
    generation = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, arguments, environment} <-
           launch_arguments(argv, options[:cwd], options[:env]),
         true <- is_binary(server.socket),
         true <- is_pid(server.daemon),
         # Keep the listener within the owned server's validated socket path length.
         name = String.slice("p-" <> generation, 0, byte_size(Path.basename(server.socket))),
         path = Path.join(Path.dirname(server.socket), name),
         args = [Server.native_helper(server), "--program-pane", path | arguments],
         split_options = [command: {:argv, args}] ++ Keyword.take(options, [:axis, :size]),
         {:ok, command} <-
           Action.split_with_process(target, Pane.launched(name), split_options) do
      cleanup_timeout = Keyword.get(options, :cleanup_timeout, @cleanup_ms)

      Lifetime.start(path, server.daemon, deadline, cleanup_timeout, fn lease ->
        launch = {command, environment, generation, name}
        start_pane(server, target, launch, lease, deadline, cleanup_timeout)
      end)
    else
      false -> error(:not_owned, :validation, :no_write)
      {:error, _} = error -> error
    end
  end

  defp launch_arguments([<<"/", _::binary>> | _] = argv, cwd, env)
       when is_list(argv) and length(argv) <= 59 do
    cond do
      not Enum.all?(argv, &argument?/1) ->
        error(:invalid_program_argv, :validation, :no_write, %{reason: :invalid_entry})

      IO.iodata_length(argv) > 16_000 ->
        error(:invalid_program_argv, :validation, :no_write, %{reason: :too_large})

      not is_nil(cwd) and (not argument?(cwd) or not String.starts_with?(cwd, "/")) ->
        error(:invalid_program_directory, :validation, :no_write)

      not is_map(env) or map_size(env) > 16 or not Enum.all?(env, &environment?/1) ->
        error(:invalid_program_environment, :validation, :no_write)

      true ->
        # The overrides go to the launcher on its private socket, not in argv.
        {:ok, [cwd || "" | argv], Enum.map(env, fn {key, value} -> key <> "=" <> value end)}
    end
  end

  defp launch_arguments(argv, _cwd, _env) when is_list(argv) and length(argv) > 59,
    do: error(:invalid_program_argv, :validation, :no_write, %{reason: :too_many_entries})

  defp launch_arguments(_argv, _cwd, _env),
    do: error(:invalid_program_argv, :validation, :no_write, %{reason: :invalid_executable})

  defp argument?(value),
    do:
      is_binary(value) and byte_size(value) <= 16_000 and :binary.match(value, <<0>>) == :nomatch

  defp environment?({key, value}),
    do:
      is_binary(key) and byte_size(key) in 1..128 and
        Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, key) and argument?(value) and
        byte_size(value) <= 1024

  defp admit(server, target, deadline) do
    with :ok <- Ref.validate(target, target.server_instance),
         {:ok, budget} <- remaining(deadline, :validation),
         :ok <- Daemon.owns(server, budget),
         {:ok, _} <- remaining(deadline, :capabilities),
         {:ok, report} <- Capabilities.observe_deadline(server, deadline, true),
         :ok <- require_release(report.daemon_version),
         :ok <- Ref.validate(target, report.server_instance),
         :ok <- require_primitives(report) do
      {:ok, report}
    end
  end

  # The release gate of every function the program claims list. Capability
  # discovery has already refused a release outside the registry.
  @doc false
  @spec require_release(String.t()) :: :ok | {:error, Error.t()}
  def require_release(version) do
    observed = Capabilities.parse_release(version)

    case Enum.reject(@claims, &reached?(observed, first_release(&1))) do
      [] ->
        :ok

      unmet ->
        required =
          unmet |> Enum.max_by(&first_release/1) |> then(&Capabilities.claim(&1)["since"])

        {:error,
         %Error{
           kind: :unsupported_program_profile,
           phase: :validation,
           certainty: :no_write,
           details: %{
             claims: unmet,
             observed: version,
             required: required,
             remedy: "Use tmux #{required}, or a newer release that capability discovery accepts."
           }
         }}
    end
  end

  defp reached?({:ok, observed}, first), do: observed >= first
  defp reached?(:error, _first), do: false

  defp first_release(claim) do
    {:ok, first} = Capabilities.parse_release(Capabilities.claim(claim)["since"])
    first
  end

  defp require_primitives(report) do
    Enum.reduce_while(required_primitives(), :ok, fn id, :ok ->
      with {:ok, %{commands: commands}} <- Capabilities.require(report, id),
           :ok <- require_commands(report, commands) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp require_commands(report, commands) do
    Enum.reduce_while(commands, :ok, fn %{"name" => name}, :ok ->
      case Capabilities.command(report, name) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp start_pane(server, target, launch, lease, deadline, cleanup_timeout) do
    {command, environment, generation, channel} = launch

    with {:ok, report} <- admit(server, target, deadline),
         daemon_witness = report.daemon_witness,
         {:ok, command} <- Pane.bind_split(target, daemon_witness, command),
         {:ok, _} <- Server.prepare_command(server, command),
         {:ok, _} <- remaining(deadline, :start),
         {:ok, listener} <- Lifetime.listen(lease, deadline),
         {:ok, pane, launcher} <- Pane.split(server, target, daemon_witness, command, deadline) do
      pending = startup(server, pane, launcher, {generation, channel}, lease, daemon_witness)
      Lifetime.split(lease, pending)
      open_pane(pending, listener, environment, deadline, cleanup_timeout)
    end
  end

  defp startup(server, pane, launcher, {generation, channel}, lease, daemon_witness) do
    instance =
      case ProcessIdentity.read(launcher) do
        {:ok, instance} -> instance
        {:error, _} -> nil
      end

    %Startup{
      server: server,
      pane: pane,
      launcher: launcher,
      channel: channel,
      generation: generation,
      launcher_instance: instance,
      lease: lease,
      daemon_witness: daemon_witness
    }
  end

  defp open_pane(pending, listener, environment, deadline, cleanup_timeout) do
    with {:ok, remaining} <- remaining(deadline, :accept),
         {:ok, socket} <- channel(:gen_tcp.accept(listener, remaining), :accept) do
      # A launcher that runs again in a respawned pane must find no listener.
      :gen_tcp.close(listener)

      case bind(pending, socket, environment, deadline) do
        {:ok, %__MODULE__{}} = result ->
          result

        {:error, %Error{} = cause} ->
          try do
            failed_start(cause, pending, cleanup_timeout)
          after
            :gen_tcp.close(socket)
          end
      end
    else
      {:error, %Error{} = cause} ->
        failed_start(cause, pending, cleanup_timeout)
    end
  end

  defp failed_start(cause, pending, cleanup_timeout) do
    details = Map.put(cause.details, :pane_id, pending.pane.id)

    details =
      case Pane.remove_startup(pending, Deadline.new(cleanup_timeout)) do
        {:ok, _} ->
          Map.put(details, :cleanup, :pane_removed)

        {:error, error} ->
          Map.merge(details, %{cleanup: {:pane_removal_unproved, error}, handle: pending})
      end

    {:error, %{cause | details: details}}
  end

  defp bind(pending, socket, environment, deadline) do
    {lifetime, _ticket} = pending.lease
    launcher = pending.launcher

    with {:ok, remaining} <- remaining(deadline, :authenticate),
         {:ok, frame} <- channel(:gen_tcp.recv(socket, 0, remaining), :authenticate),
         {:ok, ^launcher} <- launcher_pid(frame),
         :ok <- peer(socket, launcher),
         {:ok, _} <- setup(Pane.setup(pending, deadline), :retain_screen),
         daemon = pending.server.daemon,
         {:ok, owner, child} <-
           channel(Owner.attach(socket, lifetime, daemon, environment, deadline), :release) do
      {:ok,
       %__MODULE__{
         server: pending.server,
         pane: pending.pane,
         owner: owner,
         pid: child,
         launcher: launcher,
         generation: pending.generation,
         lease: pending.lease,
         daemon_witness: pending.daemon_witness
       }}
    else
      {:ok, _other_launcher} -> error(:program_launcher_unproved, :authenticate)
      {:error, _} = error -> error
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
    option = {:raw, @af_unix, @so_peercred, @ucred_bytes}

    case :inet.getopts(socket, [option]) do
      {:ok, [{:raw, @af_unix, @so_peercred, <<^launcher::native-32, _::binary-size(8)>>}]} ->
        :ok

      _ ->
        error(:program_launcher_unproved, :authenticate)
    end
  end

  defp input(program, kind, value, deadline \\ Deadline.new(@open_ms)) do
    case owner_call(program, :result, deadline, :input) do
      :running -> Pane.input(program, kind, value, deadline)
      {:error, %Error{}} = error -> error
      {:error, _reason} -> error(:program_result_unproved, :input, :no_write)
      _ -> error(:program_finished, :input, :no_write)
    end
  end

  defp collect(program, deadline, phase) do
    case join_result(program, deadline, phase) do
      {:ok, exit} ->
        {screen, history} =
          case Pane.capture(program, deadline) do
            {:ok, screen, history} -> {screen, history}
            {:error, _} = error -> {error, :unavailable}
          end

        {:ok, %{exit: exit, cleanup: :retired, screen: screen, history: history}}

      :running ->
        error(:program_result_unproved, phase)

      {:error, %Error{} = error} ->
        {:error, error}

      {:error, {:exit_unproved, :retired}} ->
        {:error,
         %Error{kind: :program_result_unproved, phase: phase, details: %{cleanup: :retired}}}

      {:error, reason} ->
        {:error, %Error{kind: :program_result_unproved, phase: phase, details: %{reason: reason}}}
    end
  end

  defp join_result(program, deadline, phase) do
    case owner_call(program, :join, deadline, phase) do
      {:pending, completion} ->
        case Owner.wait_for_completion(completion, deadline) do
          :ok -> owner_call(program, :result, deadline, phase)
          :timeout -> error(:program_timeout, phase)
        end

      result ->
        result
    end
  end

  defp remove(program, result, deadline) do
    case Pane.remove_retired(program, deadline) do
      {:ok, _} ->
        finish_close(program.lease, program.owner, result, :removed, deadline)

      {:error, %Error{details: %{pane_cleanup: :replaced} = details} = error} ->
        # tmux proved the pane is no longer the program's. Nothing is left to retry.
        with {:ok, _} <-
               finish_close(program.lease, program.owner, result, :replaced, deadline) do
          {:error, %{error | details: Map.put(details, :application, result)}}
        end

      {:error, %Error{} = error} ->
        details = Map.merge(error.details, %{application: result, handle: program})
        {:error, %{error | details: details}}
    end
  end

  defp finish_close(lease, owner, result, pane_cleanup, deadline) do
    result = Map.put(result, :pane_cleanup, pane_cleanup)

    with :ok <- Lifetime.release(lease, deadline),
         :ok <- stop_owner(owner, deadline) do
      {:ok, result}
    else
      {:error, %Error{} = error} ->
        {:error, %{error | details: %{application: result, pane_cleanup: pane_cleanup}}}
    end
  end

  defp close_unproved(program, error, deadline) do
    _ = Pane.capture(program, deadline)

    case remove(program, error.details, deadline) do
      {:ok, %{pane_cleanup: :removed}} ->
        {:error, %{error | details: Map.put(error.details, :pane_cleanup, :removed)}}

      {:error, %Error{kind: :program_pane_unavailable, details: %{pane_cleanup: :replaced}}} ->
        {:error, %{error | details: Map.put(error.details, :pane_cleanup, :replaced)}}

      {:error, removal_error} ->
        details = Map.merge(error.details, %{pane_cleanup: removal_error, handle: program})
        {:error, %{error | details: details}}
    end
  end

  defp cleanup_finished?({:ok, _}), do: true

  defp cleanup_finished?({:error, %Error{details: %{pane_cleanup: evidence}}}),
    do: evidence in [:removed, :replaced]

  defp cleanup_finished?({:error, _}), do: false

  defp stop_owner(nil, _deadline), do: :ok

  defp stop_owner(owner, deadline) do
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
    after
      Deadline.remaining(deadline) ->
        Process.demonitor(monitor, [:flush])
        error(:program_timeout, :owner_retirement)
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

  defp remaining(deadline, phase) do
    case Deadline.remaining(deadline) do
      0 -> error(:program_timeout, phase)
      remaining -> {:ok, remaining}
    end
  end

  defp error(kind, phase, certainty \\ :unknown, details \\ %{}),
    do: {:error, %Error{kind: kind, phase: phase, certainty: certainty, details: details}}
end
