defmodule LibTmux.Server do
  @moduledoc """
  Describes a local tmux server for capturing state and running commands.

  `new/1` defaults `:executable` to `System.find_executable("tmux")` when
  omitted or `nil`. The optional `:cwd` defaults to the caller's working
  directory. `:env_policy` defaults to `:inherit` for `new/1` so ambient
  `TMUX` and `LIBTMUX_SOCKET*` variables stay visible unless `:env` is
  supplied; `start/1` and `with_owned/2` default to `:minimal` so owned
  servers do not copy host secrets into tmux state. Construction validates
  the path forms without checking that the executable or socket exists. A
  Server is an immutable value; constructing one with `new/1` neither
  connects to tmux nor starts it. Commands use `-N`, so a missing daemon is
  never started implicitly. `start/1` and `with_owned/2` start a private
  server and return a Server that `stop/2` can retire.

  ## Choosing the server

  `new/1` picks the socket in this order, and the first rule that applies
  wins:

  1. `:socket`, an absolute socket path, passes `-S`.
  2. `:socket_name`, a socket name, passes `-L`. Pass at most one of
     `:socket` and `:socket_name`.
  3. The `LIBTMUX_SOCKET_PATH` variable passes `-S` with its path.
  4. The `LIBTMUX_SOCKET` variable passes `-L` with its name.
  5. Otherwise no socket is passed, and tmux chooses. It follows the server
     that `TMUX` names when `:env` has one, and otherwise uses its default
     socket: `default` in the `tmux-UID` directory of `TMUX_TMPDIR`, or of
     `/tmp`.

  An explicit option ignores both variables, even an invalid one. When both
  variables are set, the path wins, as `-S` does over `-L` in tmux. A variable
  that is empty counts as unset, each one alone. The variables come from the
  `:env` option, which defaults to the caller's environment, so a Server built
  with its own `:env` ignores the caller's variables. A set variable with an
  invalid value raises `ArgumentError` that names the variable and never
  repeats its value.

  The choice is made once, in `new/1`, and `t:t/0` records it. A Server that
  chose a socket removes `TMUX` and `TMUX_PANE` from the environment it gives
  tmux, so a surrounding tmux session cannot redirect it. A Server that chose
  none keeps both, for one-shot execution and for control connections alike,
  so a program run inside tmux reaches the server it runs in. Leave `TMUX` out
  of `:env` to send a Server with no socket to tmux's default socket instead.

  ## What is on here

  Server describes the endpoint. In Elixir, observation, selection and action
  functions live in their own modules. Start with these groups:

  **Connecting.** Describe the server for one-shot commands, which do not attach
  a client. Attach a control client to an existing session for the length of a
  callback; the client closes afterwards. Run a control client under application
  supervision. See the [managed control guide](managed-control.html) for
  connection setup and the host's hook and command-alias requirements.

  - Describe: `new/1`
  - Attach for a callback: `LibTmux.Control.with_connection/2`
  - Supervise: `LibTmux.Control.start_link/1`, `LibTmux.Control.child_spec/1`

  **Owning a private server.** Start a tmux server in a private directory,
  with no inherited `TMUX` or `TMUX_PANE`, and stop it when you are done.
  `with_owned/2` does both around a function, so a program needs no shell step
  to start or clean up tmux. The process that starts the server owns it, and the
  server stops when that process exits. `stop/2` refuses a Server that
  `start/1` did not create; `kill/2` sends `kill-server` to any Server.

  - Start and stop around a function: `with_owned/2`
  - Start: `start/1`
  - Stop: `stop/2`
  - Kill any server: `kill/2`
  - Raise on failure: `kill!/2`

  **Finding one thing.** Capture a snapshot, then require one match or allow no
  match. Both reject multiple matches. Turn the chosen observation into a
  reference tied to the daemon that supplied it, ready for an action.

  - Capture: `snapshot/2`
  - Require one: `LibTmux.Selection.one/2`
  - Allow none: `LibTmux.Selection.one_or_nil/2`
  - Reference: `LibTmux.Ref.from_observation/1`

  **Listing everything.** Capture sessions, physical windows, window links, panes
  and attached clients as a `LibTmux.Snapshot`. One accessor per kind returns a
  selection from that captured graph without contacting tmux again. Capture
  failures return an error, not an empty server. Capture covers an interval
  rather than an atomic transaction; take another snapshot when fresh state is
  needed.

  - Capture: `snapshot/2`
  - Select: `LibTmux.Snapshot.sessions/1`, `LibTmux.Snapshot.windows/1`,
    `LibTmux.Snapshot.window_links/1`, `LibTmux.Snapshot.panes/1`,
    `LibTmux.Snapshot.clients/1`

  **Querying things and getting around.** Select by criteria such as
  `active: true`, or by an Elixir function; selections work with `Enum` and
  `Stream`. Navigation functions use the supplied snapshot. Plural helpers return
  selections for further filtering; a `LibTmux.WindowLink` preserves a window's
  membership in one session.

  - By criteria: `LibTmux.Selection.where/2`
  - By function: `LibTmux.Selection.filter/2`
  - Down: `LibTmux.Session.windows/2`, `LibTmux.Session.panes/2`,
    `LibTmux.Window.panes/2`
  - Focused: `LibTmux.Session.active_window/2`
  - Other relationships: `LibTmux.Snapshot.related/4`

  **Changing things.** Create detached sessions and windows on an existing server
  using one-shot execution. Each returns the created ID and a verified bound
  `LibTmux.Ref` (or `nil` when post-create incarnation confirmation fails).
  Split a pane to create a pane and get its ID and verified bound reference on
  either transport. Rename a session or a window. Send literal bytes or named
  keys such as `"Enter"` to a pane. Split, rename and input accept a `Ref` or
  observation struct. Domain bang variants return completed values or raise;
  nonbang variants return `{:ok, result}` for completed commands and
  `{:error, error}` otherwise. See the [action guide](one-shot-actions.html) and
  [recovery guide](recovery.html).

  - Create: `new_session/3`, `LibTmux.Session.new_window/4`
  - Split: `LibTmux.Pane.split/3`
  - Rename: `LibTmux.Session.rename/4`, `LibTmux.Window.rename/4`
  - Send literal bytes: `LibTmux.Pane.send_text/4`
  - Send named keys: `LibTmux.Pane.send_keys/4`

  **Reading screens, options and formats.** Capture pane screen bytes through
  one-shot execution, which requires a Server. On a control connection, execute a
  request that reads a field or writes a server user option. Submit the request
  and keep the returned `LibTmux.Operation` when the result needs to remain
  available for independent inspection.

  - Screen: `LibTmux.Pane.capture/3`
  - Execute: `LibTmux.Control.execute/3`
  - Read a field: `LibTmux.Control.Request.field/2`
  - Write a user option: `LibTmux.Control.Request.set_user_option/2`
  - Submit: `LibTmux.Control.submit/3`

  **Running any other command.** Build a command to run any other tmux command.
  Running executes one command with literal arguments and returns bounded output
  and exit evidence. Configured server hooks can still run. Targeted one-shot
  actions check the observed server identity before writing, leaving a race if
  the daemon is replaced between that check and the command. Use a qualified
  Control connection for mutations bound to one daemon instance.

  - Build: `LibTmux.Command.new/2`
  - Build an identity probe or literal reply: `probe_command/1`
  - Wait on a channel: `wait_for/3`, `wait_for!/3`, `wait_for_command/2`
  - Run: `run/3`

  ## One-shot read hooks

  `LibTmux.Option.get/4` and `LibTmux.Pane.capture/3` read command output
  on an ordinary tmux client. A read hook can print to that same client.
  Each native read checks the applicable session hook on the same client.
  Keep hook configuration and command aliases stable during that read.

  A hook may contain native `wait-for` commands with no flag or one of
  `-L`, `-S` and `-U`. Channel names may use ASCII letters, digits,
  `_`, `.`, `:`, `@` and `-`, with a leading character other than `-`.
  Other configured hooks yield `:unqualified_hook` after a successful
  native read. tmux still runs the configured hook.

  ## Examples

  Start a private server for the length of a function. This creates a
  session, lists its panes, and leaves nothing behind:

  ```elixir
  alias LibTmux.{Selection, Server, Snapshot}

  tmux = System.find_executable("tmux")

  Server.with_owned([executable: tmux], fn server ->
    command = {:argv, ["/bin/cat"]}
    {:ok, _} = Server.new_session(server, "demo", command: command)

    server
    |> Server.snapshot!()
    |> Snapshot.panes()
    |> Enum.map(& &1.id)
  end)
  ```

  The result is `["%0"]`. To inspect a server that already runs, set
  `executable` to the absolute tmux executable and `socket` to the
  absolute socket path of that server. Leave out
  `socket` to follow `LIBTMUX_SOCKET_PATH`, `LIBTMUX_SOCKET` or tmux's default
  socket. This example captures once and lists each physical window's active
  pane:

  ```elixir
  alias LibTmux.{Selection, Server, Snapshot}

  server =
    Server.new(
      executable: executable,
      socket: socket,
      env: Map.drop(System.get_env(), ["TMUX", "TMUX_PANE"])
    )

  snapshot = Server.snapshot!(server)

  snapshot
  |> Snapshot.panes()
  |> Selection.where(active: true)
  |> Enum.map(& &1.id)
  ```

  The result is a list of pane IDs, such as `["%0", "%2"]`, with linked
  windows counted once. The [capture and filter guide](first-task.html) has
  a complete command-line program. For an isolated server and cleanup, use
  the [owned-server recipe](owned-server.html).
  """

  alias LibTmux.{Capture, Command, Error, Format, Options}
  alias LibTmux.Server.Probe
  alias LibTmux.Transport.{Native, OneShot}

  @invalid_paths "server executable, socket and cwd must be absolute NUL-free paths"
  @invalid_name "one file name with no slash or NUL byte, and not a dot directory entry"

  @enforce_keys [:executable, :cwd, :env]
  @derive {Inspect, only: []}
  defstruct [
    :executable,
    :socket,
    :socket_name,
    :cwd,
    :env,
    :daemon,
    :native_helper,
    :control_backport_sha256
  ]

  @typedoc """
  A local server descriptor; constructing it neither connects nor reserves server identity.

  At most one of `:socket` and `:socket_name` is set. When both are `nil`,
  tmux chooses the socket from its environment. `daemon` names the process
  that owns a server created by `start/1` and is `nil` for every other Server.
  """
  @type t :: %__MODULE__{
          executable: String.t(),
          socket: String.t() | nil,
          socket_name: String.t() | nil,
          cwd: String.t(),
          env: %{optional(binary()) => binary()},
          daemon: pid() | nil,
          native_helper: Path.t() | nil,
          control_backport_sha256: String.t() | nil
        }
  @typedoc "Owned-server environment inheritance policy: `:minimal` keeps safe locale/path/runtime vars; `:inherit` copies the full host environment."
  @type env_policy :: :minimal | :inherit

  @typedoc """
  Descriptor inputs.

  The executable, `:socket` and cwd are absolute NUL-free paths. `:socket_name`
  is a single file name without a slash or NUL that is not `.` or `..`.
  `:native_helper` is an absolute path to a trusted helper from the same
  libtmux build. Omit it for the installed application's helper.
  For a verified control-cleanup backport, pass the lowercase SHA-256 of the
  daemon executable from your qualified build as `:control_backport_sha256`.
  The library checks the running daemon's executable when qualifying control.
  """
  @type option ::
          {:executable
           | :socket
           | :socket_name
           | :cwd
           | :native_helper
           | :control_backport_sha256, String.t() | nil}
          | {:env, %{optional(binary()) => binary()}}
          | {:env_policy, env_policy()}

  @doc """
  Constructs a descriptor for an existing server without connecting or creating it.

  Defaults `:executable` to `System.find_executable("tmux")` when omitted or
  `nil`. Pass a socket path in `:socket` or a name in `:socket_name`. With
  neither option, the descriptor reads `LIBTMUX_SOCKET_PATH`, then
  `LIBTMUX_SOCKET`, from `:env`. If both are unset, tmux follows `TMUX` in
  that environment or uses its default socket. See "Choosing the server" in
  the module documentation. Raises `ArgumentError` for conflicting or invalid
  input, naming a variable but never its value.

  See the [worked example](first-task.html).
  """
  @spec new([option()]) :: t()
  def new(options \\ []) do
    options =
      Keyword.validate!(options, [
        :executable,
        :socket,
        :socket_name,
        :native_helper,
        :control_backport_sha256,
        :env,
        env_policy: :inherit,
        cwd: File.cwd!()
      ])

    executable =
      case options[:executable] do
        nil ->
          System.find_executable("tmux") ||
            raise ArgumentError, "tmux executable not found on PATH; pass :executable explicitly"

        value ->
          value
      end

    env_policy = options[:env_policy]

    unless Options.env_policy?(env_policy),
      do: raise(ArgumentError, ":env_policy must be :minimal or :inherit")

    env =
      case {env_policy, options[:env]} do
        {:inherit, nil} ->
          System.get_env()

        {:inherit, given} ->
          given

        {:minimal, nil} ->
          Options.minimal_env()

        {:minimal, given} ->
          unless Options.env_map?(given),
            do: raise(ArgumentError, ":env must be a map of binary names to binary values")

          Map.merge(Options.minimal_env(), given)
      end

    unless path?(executable) and path?(options[:cwd]),
      do: raise(ArgumentError, @invalid_paths)

    helper = options[:native_helper]
    if helper != nil, do: Native.executable(helper)

    digest = options[:control_backport_sha256]

    unless is_nil(digest) or
             (is_binary(digest) and byte_size(digest) == 64 and
                Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)),
           do:
             raise(ArgumentError, ":control_backport_sha256 requires a lowercase SHA-256 digest")

    {socket, socket_name} =
      case Keyword.take(options, [:socket, :socket_name]) do
        [] -> from_environment(env)
        [{:socket, socket}] -> {path!(socket, @invalid_paths), nil}
        [{:socket_name, name}] -> {nil, name!(name, ":socket_name must be #{@invalid_name}")}
        [_, _] -> raise ArgumentError, "pass at most one of :socket and :socket_name"
      end

    %__MODULE__{
      executable: executable,
      socket: socket,
      socket_name: socket_name,
      cwd: options[:cwd],
      env: env,
      native_helper: helper,
      control_backport_sha256: digest
    }
  end

  defp from_environment(env) do
    cond do
      path = variable(env, "LIBTMUX_SOCKET_PATH") ->
        {path!(path, "LIBTMUX_SOCKET_PATH must be an absolute NUL-free path"), nil}

      name = variable(env, "LIBTMUX_SOCKET") ->
        {nil, name!(name, "LIBTMUX_SOCKET must be #{@invalid_name}")}

      true ->
        {nil, nil}
    end
  end

  defp variable(env, name) when is_map(env) do
    case Map.get(env, name) do
      "" -> nil
      value -> value
    end
  end

  defp variable(_env, _name), do: nil

  defp path?(value), do: Options.path?(value)

  defp path!(value, message),
    do: if(path?(value), do: value, else: raise(ArgumentError, message))

  defp name!(value, message),
    do: if(name?(value), do: value, else: raise(ArgumentError, message))

  defp name?(value),
    do:
      is_binary(value) and value not in ["", ".", ".."] and
        :binary.match(value, [<<0>>, "/"]) == :nomatch

  @typedoc """
  Inputs for `start/1`.

  `:executable` defaults to `System.find_executable("tmux")` when omitted or
  `nil`. `:root` is the directory that holds the private directory and defaults
  to `System.tmp_dir!/0`. `:config_file` defaults to `"/dev/null"`.
  `:env_policy` defaults to `:minimal`; `:env` overlays the daemon's
  environment. `TMUX`, `TMUX_PANE`, `LIBTMUX_SOCKET`, and `LIBTMUX_SOCKET_PATH`
  never reach it. `:timeout` bounds startup, in milliseconds. `:native_helper`
  accepts an absolute helper path or `{:embedded, bytes}` from the same libtmux
  build. Embedded bytes are staged in the private server directory and retained
  until server retirement is proved.
  """
  @type start_option ::
          {:executable, String.t() | nil}
          | {:root, String.t()}
          | {:config_file, String.t()}
          | {:env, %{optional(binary()) => binary()}}
          | {:env_policy, env_policy()}
          | {:native_helper, Path.t() | {:embedded, binary()}}
          | {:timeout, 1..600_000}

  @doc """
  Starts a private tmux server and returns a Server for it.

  Defaults `:executable` to `System.find_executable("tmux")` when omitted or
  `nil`. Defaults `:env_policy` to `:minimal`, keeping only safe path, locale,
  terminal, user, and runtime-directory variables from the host before
  applying `:env`; pass `env_policy: :inherit` to copy the full host
  environment.

  The server runs in the foreground under libtmux's native helper, in a
  directory of its own below `:root`: the directory has mode 700, holds the
  socket and is `TMUX_TMPDIR` for the daemon and its panes. The daemon never
  inherits `TMUX` or `TMUX_PANE`, reads `:config_file` (an empty file by
  default), and stays up with no session. `start/1` returns when the socket
  answers, or when `:timeout` (5000 ms by default) ends.

  The process that calls `start/1` owns the server. When it exits, the daemon
  stops and its directory is removed. If the VM is killed, the native helper
  still retires the daemon, but the directory stays. Other processes may use
  the returned Server. Stop it with `stop/2` as soon as the work is done, or
  use `with_owned/2`.

  Returns `{:error, error}` for an invalid option, a socket path that would
  exceed the 107 usable bytes of `sun_path`, a daemon that cannot start or
  exits before it answers, and a timeout. When startup fails after launch,
  the private directory remains if retirement is unknown. It starts only
  on Linux.

  ## Examples

  ```elixir
  alias LibTmux.Server

  {:ok, server} = Server.start()
  {:ok, _} = Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})
  :ok = Server.stop(server)
  ```
  """
  @spec start([start_option()]) :: {:ok, t()} | {:error, Error.t()}
  def start(options \\ []), do: LibTmux.Server.Daemon.start(options, self())

  @doc """
  Stops a server that `start/1` created and removes its directory.

  Sends `kill-server`, waits until the native helper proves that the daemon
  has exited, and removes the directory. Stopping a server
  that already stopped returns `:ok`. If the daemon still answers when
  `:timeout` (5000 ms by default) ends, or the directory cannot be removed,
  it returns `{:error, error}` and keeps the directory; call it again to
  retry.

  Any process holding the retired descriptor from `start/1` can call
  `stop/2` again and receive `:ok`. A descriptor built by `new/1` returns
  `{:error, error}` with kind `:not_owned`, even for the same socket.
  """
  @spec stop(t(), [{:timeout, 1..600_000}]) :: :ok | {:error, Error.t()}
  def stop(server, options \\ []) do
    timeout = Keyword.get(options, :timeout, 5000)

    unless Keyword.keys(options) -- [:timeout] == [] and is_integer(timeout) and
             timeout in 1..600_000,
           do: raise(ArgumentError, "the only stop option is :timeout, in 1..600000 ms")

    LibTmux.Server.Daemon.stop(server, timeout)
  end

  @doc "Starts a private server with default options, calls `fun`, and stops it afterwards."
  @spec with_owned((t() -> result)) :: result when result: term()
  def with_owned(fun) when is_function(fun, 1), do: with_owned([], fun)

  @doc """
  Starts a private server, calls `fun` with it and stops it afterwards.

  Takes the options of `start/1`. Returns the value of `fun`. A start failure
  raises its `LibTmux.Error` before `fun` runs. The server stops when `fun`
  returns, raises, throws or exits. If `fun` completes and the stop fails,
  `with_owned/2` raises the stop error; a failing stop never replaces an
  exception from `fun`.

  ## Examples

  ```elixir
  alias LibTmux.Server

  Server.with_owned(fn server ->
    command = {:argv, ["/bin/cat"]}
    {:ok, _} = Server.new_session(server, "demo", command: command)
    Server.snapshot!(server)
  end)
  ```
  """
  @spec with_owned([start_option()], (t() -> result)) :: result when result: term()
  def with_owned(options, fun) when is_function(fun, 1) do
    case start(options) do
      {:ok, server} ->
        outcome =
          try do
            {:ok, fun.(server)}
          catch
            kind, reason -> {kind, reason, __STACKTRACE__}
          end

        stopped = stop(server)

        case {outcome, stopped} do
          {{:ok, value}, :ok} -> value
          {{:ok, _value}, {:error, error}} -> raise error
          {{kind, reason, stacktrace}, _stopped} -> :erlang.raise(kind, reason, stacktrace)
        end

      {:error, error} ->
        raise error
    end
  end

  @doc """
  Kills the server with `kill-server`, whoever started it.

  Returns `{:ok, result}` when tmux acknowledges the command and
  `{:error, error}` otherwise, for example when no server answers. The
  command ends every session and pane on the server. It does not remove the
  directory of a server from `start/1`; use `stop/2` for that. The only
  option is `timeout` (5000 ms by default). See `LibTmux.Action` for outcomes.

  ## Examples

  ```elixir
  alias LibTmux.Server

  Server.kill(server)
  ```
  """
  @spec kill(t(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(server, options \\ []),
    do: LibTmux.Action.run(:kill_server, server, nil, nil, options)

  @doc "Returns `:ok` when `kill/2` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(t(), [LibTmux.Action.option()]) :: :ok
  def kill!(server, options \\ []), do: server |> kill(options) |> LibTmux.Action.unwrap()

  @doc """
  Creates a named detached session on an existing server through one-shot
  execution or a qualified Control connection.

  Returns `{:ok, result}` on completion, with `%{id: session_id, ref: ref}`
  as its value, where `ref` is a verified bound `LibTmux.Ref` (otherwise `nil`
  if post-create incarnation confirmation fails). One-shot owned servers confirm
  via their daemon owner without an extra tmux command; borrowed servers run
  one bounded identity probe; qualified Control binds to the connection's
  verified instance. There is no observed target to validate; this command
  acts on the answering server. It never starts a missing server. A missing
  endpoint or duplicate session name returns an error with execution evidence.

  Names contain 1..1024 UTF-8 bytes without control characters. Format syntax
  stays literal; tmux's version-dependent name normalization still applies.
  Options are `timeout` (5000ms), literal `cwd`, and `command`: `:default`,
  `{:shell, nonempty_bytes}` or `{:argv, [program | arguments]}`. Command forms
  follow `LibTmux.Pane.split/3`, except `:empty` is unsupported for creation.
  Acknowledgement does not prove that the program started or finished.
  See `LibTmux.Action` for completion and failure handling.

  ## Examples

  ```elixir
  alias LibTmux.Server

  Server.new_session(server, "extra-work", command: {:argv, ["/bin/cat"]})
  ```
  """
  @spec new_session(LibTmux.Action.connection(), binary(), [LibTmux.Action.creation_option()]) ::
          {:ok, LibTmux.Action.result(LibTmux.Action.creation_value())}
          | {:error, LibTmux.Action.error()}
  def new_session(server, name, options \\ []),
    do: LibTmux.Action.run(:new_session, server, nil, name, options)

  @doc "Returns the created session value when `new_session/3` completes; raises the original error otherwise."
  @spec new_session!(LibTmux.Action.connection(), binary(), [LibTmux.Action.creation_option()]) ::
          LibTmux.Action.creation_value()
  def new_session!(server, name, options \\ []),
    do: server |> new_session(name, options) |> LibTmux.Action.unwrap()

  @typedoc "Options for `wait_for/3`."
  @type wait_for_option ::
          {:timeout, 1..600_000} | {:mode, :wait | :signal | :lock | :unlock}

  @doc """
  Waits for, signals, locks, or unlocks a named tmux `wait-for` channel.

  Channels must match `[A-Za-z0-9_.:@][A-Za-z0-9_.:@-]{0,127}`. On tmux `< 3.6`
  builds linked against `libutempter`, a closing pane's `SIGCHLD` can be
  dropped so `pane-died` hooks may never signal the channel; inspect
  `capabilities/2` `:pane_exit_reporting` before waiting on `pane-died`.
  """
  @spec wait_for(t(), String.t(), [wait_for_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def wait_for(%__MODULE__{} = server, channel, options \\ []),
    do: LibTmux.Action.run(:wait_for, server, nil, channel, options)

  @doc "Returns `:ok` when `wait_for/3` completes; raises otherwise."
  @spec wait_for!(t(), String.t(), [wait_for_option()]) :: :ok
  def wait_for!(%__MODULE__{} = server, channel, options \\ []),
    do: server |> wait_for(channel, options) |> LibTmux.Action.unwrap()

  @doc "Builds a validated `wait-for` `LibTmux.Command` (for hooks such as `LibTmux.Hook.set!/5`)."
  @spec wait_for_command(String.t(), :wait | :signal | :lock | :unlock) :: Command.t()
  def wait_for_command(channel, mode \\ :wait),
    do: LibTmux.Action.wait_for_command(channel, mode)

  @doc """
  Builds a command that prints the daemon's identity or a literal reply.

  `:daemon_identity` prints the native PID and start time in Unix seconds,
  separated by a space. `{:literal, text}` prints 1–128 printable ASCII
  bytes. Both end with one newline. Construction performs no I/O and raises
  `ArgumentError` for an invalid input.

  Keep the native `list-commands` command unaliased. The required tmux
  releases define no `after-list-commands` hook. `run/3` runs the probe on
  an existing daemon. `LibTmux.Command.render/2` can also put the command
  into a trusted conditional. The surrounding commands keep their own hooks.
  """
  @spec probe_command(:daemon_identity | {:literal, binary()}) :: Command.t()
  def probe_command(:daemon_identity), do: Probe.command(~S"#{pid} #{start_time}")

  def probe_command({:literal, text}) when is_binary(text) and byte_size(text) in 1..128 do
    if Regex.match?(~r/\A[\x20-\x7E]+\z/, text) do
      Probe.command(Format.literal(text))
    else
      invalid_probe!()
    end
  end

  def probe_command(_probe), do: invalid_probe!()

  defp invalid_probe!() do
    raise ArgumentError, "expected :daemon_identity or a literal of 1..128 printable ASCII bytes"
  end

  @doc """
  Runs one trusted command without attaching; returns bounded output and exit evidence.

  The options are those of `LibTmux.Transport.OneShot.run/3`, except
  `:keep_tmux_context` and `:native_helper`, which belong to the descriptor.
  Raises `ArgumentError` for a Server built by hand
  whose `socket` or `socket_name` is not `nil` or a string, or that sets both.

  See the [worked example](advanced-execution.html).
  """
  @spec run(t(), Command.t(), [OneShot.option()]) :: {:ok, OneShot.result()} | {:error, Error.t()}
  def run(%__MODULE__{} = server, %Command{} = command, options \\ []) do
    options =
      [cwd: server.cwd, env: server.env]
      |> Keyword.merge(options)
      |> Keyword.put(:keep_tmux_context, follows_tmux?(server))
      |> Keyword.put(:native_helper, native_helper(server))

    case OneShot.run(server.executable, arguments(server, command), options) do
      {:ok, %{exit_status: 0} = result} ->
        {:ok, result}

      {:ok, result} ->
        code =
          if Regex.match?(~r/\Acan't find (?:pane|window|session):/, result.stderr),
            do: :not_found,
            else: :other

        {:error,
         %Error{kind: :command_error, phase: :command, details: Map.put(result, :code, code)}}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  @spec native_helper(t()) :: Path.t()
  def native_helper(%__MODULE__{native_helper: helper}), do: Native.executable(helper)

  @doc false
  def prepare_command(%__MODULE__{} = server, %Command{} = command) do
    LibTmux.Transport.Native.Protocol.prepare_process(
      server.executable,
      arguments(server, command),
      cwd: server.cwd,
      env: server.env,
      keep_tmux_context: follows_tmux?(server)
    )
  end

  @doc false
  def follows_tmux?(%__MODULE__{socket: nil, socket_name: nil}), do: true
  def follows_tmux?(%__MODULE__{}), do: false

  defp arguments(server, command),
    do: ["-N", "-u" | socket_arguments(server)] ++ Command.argv(command)

  @doc false
  def socket_arguments(%__MODULE__{socket: nil, socket_name: nil}), do: []

  def socket_arguments(%__MODULE__{socket: socket, socket_name: nil}) when is_binary(socket),
    do: ["-S", socket]

  def socket_arguments(%__MODULE__{socket: nil, socket_name: name}) when is_binary(name),
    do: ["-L", name]

  def socket_arguments(%__MODULE__{}),
    do: raise(ArgumentError, "a server names at most one socket, as a string")

  @doc false
  def valid_socket?(%__MODULE__{socket: nil, socket_name: nil}), do: true

  def valid_socket?(%__MODULE__{socket: socket, socket_name: nil}),
    do: path?(socket) and byte_size(socket) <= 32_000

  def valid_socket?(%__MODULE__{socket: nil, socket_name: name}),
    do: name?(name)

  def valid_socket?(%__MODULE__{}), do: false

  @doc """
  Observes named native tmux prerequisites without attaching or creating resources.

  The bounded report contains the daemon's version and observed OS instance,
  not the client executable's version. This descriptor remains unbound: a later
  call can reach a replacement daemon. Reports do not authorize later mutations.
  The `:borrowed_control` field reports `:qualified` or `:unverified` with the
  reason. Older daemon builds can qualify through `:control_backport_sha256`.
  The `:pane_exit_reporting` field reports whether retained pane exits arrive
  promptly (upstream tmux 3.6+, or Linux ELF `DT_NEEDED` check on older builds).
  Unknown release profiles and uncertain or changed evidence return an error.
  The native `list-commands` bootstrap must remain unaliased throughout the
  call, without concurrent administrative changes. Discovery does not inspect
  or repair that prerequisite. An owned private server supplies it by default.
  Pass `native_commands: true` to retain the daemon's advertised command
  names, aliases and usage in the same observation budget.
  See `LibTmux.Capabilities` for pure checks and the native-primitive scope.
  """
  @spec capabilities(t(), [LibTmux.Capabilities.option()]) ::
          {:ok, LibTmux.Capabilities.t()} | {:error, Error.t()}
  def capabilities(%__MODULE__{} = server, options \\ []),
    do: LibTmux.Capabilities.observe(server, options)

  @doc "Observes native tmux prerequisites or raises `LibTmux.Error`."
  @spec capabilities!(t(), [LibTmux.Capabilities.option()]) :: LibTmux.Capabilities.t()
  def capabilities!(%__MODULE__{} = server, options \\ []) do
    case capabilities(server, options) do
      {:ok, report} -> report
      {:error, error} -> raise error
    end
  end

  @doc """
  Captures a new graph explicitly, with bounded work and read retries.

  A live server with zero sessions returns a complete graph with empty
  sessions, windows, window links, panes and clients.

  See the [worked example](first-task.html).
  """
  @spec snapshot(t(), [Capture.option()]) :: {:ok, LibTmux.Snapshot.t()} | {:error, Error.t()}
  def snapshot(server, options \\ []), do: Capture.fetch(server, options)

  @doc """
  Captures a graph and returns work diagnostics on success or failure.

  The options are those of `snapshot/2`. Use `commands` for calls to the
  one-shot transport, including failed calls, and `bytes` for retained stdout
  and stderr bytes charged to the capture budget. An overflowing response
  contributes its retained prefix. Capture-wide limits can stop work before
  another call is made.

  Each fallback names the entity and text fields of the oversized listing,
  its effective response ceiling, and the batch and individual reads
  attempted after the listing retired. These counts include failed reads.
  There are at most three records per capture attempt.
  The diagnostics contain counts and field names. Capture errors keep their
  original details, which may include captured output.

  See the [worked example](observations.html#diagnose-capture-work).
  """
  @spec snapshot_with_diagnostics(t(), [Capture.option()]) ::
          {:ok, LibTmux.Snapshot.t(), Capture.diagnostics()}
          | {:error, Error.t(), Capture.diagnostics()}
  def snapshot_with_diagnostics(server, options \\ []),
    do: Capture.fetch_with_diagnostics(server, options)

  @doc """
  Captures a graph or raises the same structured capture error.

  See the [worked example](first-task.html).
  """
  @spec snapshot!(t(), [Capture.option()]) :: LibTmux.Snapshot.t()
  def snapshot!(server, options \\ []) do
    case snapshot(server, options) do
      {:ok, snapshot} -> snapshot
      {:error, error} -> raise error
    end
  end
end
