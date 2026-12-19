defmodule LibTmux.Control do
  @moduledoc """
  Persistent control connection for running multiple tmux commands on one client.

  Start with `with_connection/2` (or `with_connection!/2` to unwrap the
  callback value) to own startup and cleanup around a callback. See the
  [managed control guide](managed-control.html) and [cheatsheet](cheatsheet.html).

  ## Examples

  ```elixir
  alias LibTmux.{Control, Pane, Server}

  Server.with_owned(fn server ->
    %{id: sid} = Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
    {:ok, snap} = Server.snapshot(server)
    [pane] = Enum.to_list(LibTmux.Snapshot.panes(snap))

    Control.with_connection!(
      [server: server, session: {:existing, sid}, lane: :host_qualified],
      fn control ->
        %{ref: created} = Pane.split!(control, pane, command: {:argv, ["/bin/cat"]})
        :ok = Pane.send_text!(control, created, "hello")
        created.id
      end
    )
  end)
  ```

  ## Guarantees and limits

  - Use `execute/3` to obtain a command outcome after wire retirement and
    record reclamation. Canonical `:failed`, `:skipped` and `:unknown` outcomes
    remain values, including from bang functions; acknowledgement does not prove
    external program completion.
  - A successful scope returns `{:ok, callback_value}` after proven cleanup.
    `LibTmux.Control.ScopeFailure` preserves the callback outcome when cleanup
    fails. `LibTmux.Control.ExecutionError` carries the operation handle and
    recovery context for errors after admission.
  - Starting a connection explicitly attaches to an existing session. The host
    must qualify effective hooks, aliases and stream writers for its lifetime;
    `lane: :host_qualified` declares that work without performing it. Each
    handle stays pinned to one epoch. Pinning does not authenticate unqualified
    output or defend against arbitrary writes to internal tables. Local
    selections never attach, and commands never replay, refresh or change
    transport.
  - For independently retained results, use `submit/3` and `LibTmux.Operation`.
    Awaiting a retained result does not reclaim its record. See the
    [advanced execution guide](advanced-execution.html) for explicit ownership.
    `request_close/1` closes write authority for the entire epoch through
    reserved capacity; it neither proves retirement nor rolls back effects.
  """

  alias LibTmux.{Deadline, Error, Operation}

  alias LibTmux.Control.{
    Admission,
    Exchange,
    ExecutionError,
    Inbox,
    Lifetime,
    Records,
    Request,
    Start
  }

  @enforce_keys [:owner, :view, :lifetime, :endpoint]
  @derive {Inspect, only: []}
  defstruct @enforce_keys
  @typedoc "A handle pinned to one owner and connection epoch; it never follows a replacement."
  @opaque t :: %__MODULE__{}

  @doc false
  def native_helper(%__MODULE__{endpoint: endpoint}), do: endpoint[:native_helper]

  @doc false
  def server_instance(%__MODULE__{endpoint: endpoint}), do: endpoint.instance

  @typedoc "Explicit attachment policy and bounded startup settings; capacities count slots and timeouts use milliseconds."
  @type start_option ::
          {:server, LibTmux.Server.t()}
          | {:session, {:existing, String.t()}}
          | {:lane, :host_qualified}
          | {:timeout, 1..600_000}
          | {:capacity | :metadata_capacity | :waiter_capacity, 1..256}
          | {:retention_ms, 1..600_000}

  @typedoc "A positive millisecond budget shared by all stages of one lifecycle or submission call."
  @type call_option :: {:timeout, pos_integer()}

  @typedoc "Startup options plus a separate cleanup allowance of 1..950ms, default 950ms; callback duration has no library timer."
  @type scope_option :: start_option() | {:cleanup_timeout, 1..950}

  @typedoc "An observed close reason, its error phase and at most 8192 captured stderr bytes; not proof of effects or complete stderr."
  @type terminal_diagnostic :: %{reason: atom(), phase: atom(), stderr: binary()}

  @typedoc "A pinned epoch's current phase, identity and terminal evidence; retirement and unknown cleanup are distinct."
  @type connection_status :: %{
          epoch: reference() | nil,
          generation: non_neg_integer(),
          phase: :starting | :ready | :closing | :retired | :unknown,
          instance: String.t() | nil,
          terminal: terminal_diagnostic() | nil | :unavailable
        }

  @doc """
  Starts a linked connection and returns `{:ok, root, control}`.

  Require `server: %LibTmux.Server{}`, `session: {:existing, "$id"}` and
  `lane: :host_qualified`. No session is created. The attachment is visible in
  tmux's client counts and can update session state. `no-output,ignore-size`
  suppresses pane output and excludes this client from window sizing.

  For a borrowed server, startup first checks the daemon's cleanup support
  with one-shot reads. An older release needs a verified backport. See
  [borrowed servers](managed-control.html#borrowed-servers).

  `timeout` defaults to 5000ms and accepts 1..600000ms. One budget covers input
  preparation, Root startup, bootstrap, ready waiting and handoff. A fresh
  factory returns a ready handle. Runtime failures return a structured error;
  invalid trusted options raise `ArgumentError`. Ordinary OTP links remain:
  an asynchronous fatal Root exit can terminate a non-trapping caller.

  Failed startup fences its lifetime and requests exact-Root cleanup. Error
  details distinguish observed Root exit from a kill request; unknown native
  cleanup is never success. OTP can await Root exit after its initialization
  timer expires, so a strict wall-clock caller-return bound remains unqualified.

  Optional `capacity`, `metadata_capacity` and `waiter_capacity` default to 32
  and accept 1..256. `retention_ms` defaults to 60000 and accepts 1..600000.

  Ready connections buffer at most 64 KiB or 128 stdout chunks behind the
  reader. Overflow closes the whole epoch with `resource_limit`; it never
  replays commands. These receive limits do not cap borrowed-server memory.

  See the [worked example](advanced-execution.html).
  """
  @spec start_link([start_option()]) :: {:ok, pid(), t()} | {:error, Error.t()}
  def start_link(options) do
    entered_at = System.monotonic_time(:millisecond)
    Start.start(options, entered_at)
  end

  @doc """
  Runs a callback with one connection and owns its native and supervisor cleanup.

  Takes the explicit server, existing session and host qualification options
  from `start_link/1`. The callback runs in the calling process. Its duration
  is separate from startup and `cleanup_timeout` (default 950ms). A dedicated
  connection owner also requests cleanup when that caller dies.

  Returns `{:ok, value}` after proven connection retirement and Root exit.
  Cleaned-up exceptions, throws and exits are re-raised with their original
  stacktrace. If cleanup fails, returns `{:error, ScopeFailure}` containing the
  callback's original value or exception and separate cleanup evidence.
  Startup failures return `{:error, Error}`; invalid options raise.

  The control handle is scoped to the callback. Explicit reconnect is allowed
  inside it; cleanup permanently fences new epochs and retires the current one.
  Escaped handles cannot reconnect after the scope. Startup retains `start_link/1`'s OTP initialization
  limitation; a timeout can report unknown cleanup while its owner is still
  unwinding startup. It does not promise a hard native process-exit deadline.

  ## Examples

  ```elixir
  alias LibTmux.Control

  Control.with_connection(options, fn control ->
    Control.execute(control, LibTmux.Control.Request.field("pid"))
  end)
  ```
  """
  @spec with_connection([scope_option()], (t() -> value)) ::
          {:ok, value} | {:error, Error.t() | LibTmux.Control.ScopeFailure.t(value)}
        when value: var
  def with_connection(options, callback), do: LibTmux.Control.Scope.run(options, callback)

  @doc """
  Runs `callback` with a scoped connection, returning its value directly or raising.

  Raises `LibTmux.Error` on startup failure or `LibTmux.Control.ScopeFailure`
  when cleanup cannot be proved. If `callback` itself returns `{:error, reason}`,
  that tuple is returned directly without double-wrapping.
  """
  @spec with_connection!([scope_option()], (t() -> value)) :: value when value: var
  def with_connection!(options, callback) do
    case with_connection(options, callback) do
      {:ok, value} -> value
      {:error, error} -> raise error
    end
  end

  @doc false
  def scope_close(%__MODULE__{} = control, %Deadline{} = deadline) do
    :ok = Lifetime.shutdown(control.lifetime)

    result =
      with {:ok, endpoint} <- read(control.owner, control.view, control.lifetime),
           true <- endpoint.manager == control.endpoint.manager do
        Exchange.call(endpoint.inbox, endpoint.epoch, deadline, {:connection, :shutdown})
      else
        false -> failure(:stale_connection)
        error -> error
      end

    lifecycle_result(result, :close)
  end

  @doc """
  Builds a permanent supervisor child spec without attaching.

  Prepares bounded detached inputs and one lifetime shared by all factory
  invocations. Each invocation starts its own configured startup budget.
  A restarted nonfresh lifetime returns an inert handle and never attaches
  automatically. Proven retirement permits explicit `reconnect/2`; unknown
  cleanup refuses it. Old handles never follow a replacement Root or Manager.

  `Supervisor.start_child/2` and `Supervisor.restart_child/2` return the new
  handle as their third info element. After an automatic restart, use
  `Supervisor.terminate_child/2` followed by `Supervisor.restart_child/2` for
  fresh info. This does not clear unknown cleanup or authorize replay.

  See the [worked example](supervised-control.html).
  """
  @spec child_spec([start_option()]) :: Supervisor.child_spec()
  def child_spec(options), do: Start.child_spec(options)

  @doc false
  def from_descriptor(%{owner: owner, view: view, lifetime: lifetime}) do
    with {:ok, endpoint} <- read(owner, view, lifetime),
         :ok <- ready(endpoint),
         {:ok, _template} <- Operation.prepare(endpoint) do
      {:ok, %__MODULE__{owner: owner, view: view, lifetime: lifetime, endpoint: endpoint}}
    end
  end

  @doc false
  def from_start_descriptor(%{owner: owner, view: view, lifetime: lifetime}) do
    with {:ok, endpoint} <- read(owner, view, lifetime),
         true <-
           endpoint.records.pool === endpoint.pool and endpoint.pool.owner == endpoint.manager,
         true <-
           endpoint.inbox.owner == endpoint.manager and
             :connection in endpoint.inbox.kinds and
             endpoint.waiter_inbox.owner == endpoint.manager and
             :await in endpoint.waiter_inbox.kinds,
         :ok <- Records.validate(endpoint.records),
         :ok <- Inbox.validate(endpoint.inbox),
         :ok <- Inbox.validate(endpoint.waiter_inbox) do
      {:ok, %__MODULE__{owner: owner, view: view, lifetime: lifetime, endpoint: endpoint}}
    else
      false -> failure(:wrong_connection)
      error -> error
    end
  end

  @doc false
  def await_ready(%__MODULE__{endpoint: endpoint} = control, %Deadline{} = deadline) do
    with {:ok, acknowledged} <-
           Exchange.call(endpoint.inbox, endpoint.epoch, deadline, {:connection, :ready}),
         do: bind_reconnected(control, acknowledged)
  end

  @doc """
  Admits one request and returns its retained operation handle.

  `timeout` defaults to 5000ms and covers validation, admission, queueing,
  writes and replies under one monotonic deadline. Request binaries are
  detached before publication. Invalid input, overload or stale context before
  admission returns a no-write error. Every successful admission returns its
  Operation, even if its context disappears before publication. Inspect that
  handle for the eventual canonical result or an explicit lost-context error.

  Closing the connection can affect sibling operations. Command replies do
  not prove external program exit. Caller timeout does not authorize replay.

  See the [worked example](advanced-execution.html).
  """
  @spec submit(t(), Request.t(), [call_option()]) :: {:ok, Operation.t()} | {:error, Error.t()}
  def submit(%__MODULE__{} = control, %Request{} = request, options \\ []) do
    entered_at = System.monotonic_time(:millisecond)
    options = Keyword.validate!(options, timeout: 5000)
    deadline = Deadline.new(options[:timeout], now: entered_at)

    admit(control, request, deadline, :retained)
  end

  @doc """
  Executes one qualified request, returning its result after wire retirement
  and record reclamation. Repeated successful calls need no manual forget.

  The default 5000ms budget covers preparation, admission, execution and
  collection. Failed, skipped and unknown canonical outcomes remain values;
  acknowledgement does not establish external program completion.

  Pre-admission errors have no-write certainty. An error after admission is
  a `LibTmux.Control.ExecutionError` with the exact Operation and retained or
  lost context. Inspect that handle when available; never replay on timeout.
  The original caller owns recovery: its death permits reclamation after wire
  retirement, even if it passed the handle to another process. A live caller's
  timeout leaves the record subject to normal retention and explicit forget.
  `Operation.status/1` and `Operation.result/1` inspect it without a waiter.
  A new await needs its own slot; the expired collector releases its slot
  asynchronously when the owner processes closure.
  Use `submit/3` when a retained handle is required after successful waiting.

  ## Examples

  ```elixir
  alias LibTmux.Control

  Control.execute(control, LibTmux.Control.Request.field("pid"))
  ```
  """
  @spec execute(t(), Request.t(), [call_option()]) ::
          {:ok, Operation.result()} | {:error, Error.t() | ExecutionError.t()}
  def execute(%__MODULE__{} = control, %Request{} = request, options \\ []) do
    entered_at = System.monotonic_time(:millisecond)
    options = Keyword.validate!(options, timeout: 5000)
    deadline = Deadline.new(options[:timeout], now: entered_at)

    execute_deadline(control, request, deadline)
  end

  @doc false
  def execute_deadline(control, request, %Deadline{} = deadline) do
    with {:ok, operation} <- admit(control, request, deadline, :managed) do
      case Operation.collect(operation, deadline) do
        {:ok, result} ->
          {:ok, result}

        {:error, error} ->
          context =
            case Operation.status(operation) do
              {:ok, _status} -> :retained
              {:error, _error} -> :lost
            end

          {:error, %ExecutionError{error: error, operation: operation, context: context}}
      end
    end
  end

  @doc """
  Executes and reclaims as in `execute/3`; raises API/context errors, preserving canonical failures as values.

  See the [worked example](managed-control.html).
  """
  @spec execute!(t(), Request.t(), [call_option()]) :: Operation.result()
  def execute!(control, request, options \\ []) do
    case execute(control, request, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp admit(control, request, deadline, mode) do
    with :ok <- unexpired(deadline),
         {:ok, endpoint} <- current(control),
         :ok <- ready(endpoint),
         {:ok, request, line} <-
           Request.prepare(request, endpoint.instance, endpoint[:native_helper]),
         {:ok, template} <- Operation.prepare(endpoint),
         {:ok, lease} <-
           Admission.claim(
             endpoint.pool,
             endpoint.epoch,
             endpoint.router,
             deadline,
             byte_size(line),
             mode: mode
           ) do
      %Operation{} = operation = Operation.bind(template, lease)
      send(endpoint.manager, :wake)
      publish(control, endpoint, lease, request, deadline)
      {:ok, operation}
    else
      {:error, %Error{} = error} -> {:error, %{error | certainty: :no_write}}
      {:error, _reason} -> failure(:resource_limit)
    end
  end

  @doc """
  Admits a request or raises the same structured error.

  See the [worked example](advanced-execution.html).
  """
  @spec submit!(t(), Request.t(), [call_option()]) :: Operation.t()
  def submit!(control, request, options \\ []), do: unwrap(submit(control, request, options))

  @doc """
  Reads the pinned epoch's phase, identity and terminal diagnostics without I/O.

  `terminal` is `nil` before a terminal report, or `:unavailable` when the
  report is missing or an ended epoch has no report. A report contains `reason`, its error
  `phase` and at most 8192 raw `stderr` bytes. Empty stderr means no bytes were
  captured; the buffer may be incomplete and need not be UTF-8. It can contain
  application data and is never logged automatically.

  A terminal report can coexist with `:closing` or unknown cleanup. Its reason
  is an observed cause, not necessarily the original cause, and does not alter
  operation outcomes. Status fields are separate observations, not an atomic
  snapshot. A replacement epoch starts without the old report; old handles
  remain stale. Losing the status owner returns the existing context error.

  See the [worked example](advanced-execution.html).
  """
  @spec status(t()) :: {:ok, connection_status()} | {:error, Error.t()}
  def status(%__MODULE__{} = control) do
    result =
      with {:ok, endpoint} <- current(control) do
        %{generation: generation, phase: phase} = Lifetime.status(control.lifetime)

        if generation == endpoint.generation do
          with {:ok, terminal} <- terminal(control, endpoint, phase) do
            {:ok,
             %{
               epoch: endpoint.epoch,
               generation: generation,
               phase: phase,
               instance: endpoint.instance,
               terminal: terminal
             }}
          end
        else
          failure(:stale_connection)
        end
      end

    case result do
      {:error, %Error{} = error} -> {:error, %{error | phase: :status, certainty: :unknown}}
      success -> success
    end
  end

  @doc """
  Reads pinned connection status or raises the same structured error.

  See the [worked example](advanced-execution.html).
  """
  @spec status!(t()) :: connection_status()
  def status!(control), do: unwrap(status(control))

  @doc """
  Observes named native tmux prerequisites on this handle's fixed epoch.

  Reads the daemon version through the existing qualified lane and preserves
  its accepted instance. A closed or replaced epoch refuses; discovery never
  reconnects or changes transport. The connection must already be established;
  discovery does not broaden client/server control compatibility. Reports are
  captured data, not a Program API or new mutation authority. The version read
  inherits the connection's host qualification for hooks, aliases and writers. See
  `LibTmux.Capabilities` for pure feature checks.
  The native command inventory is available through `LibTmux.Server`.
  """
  @spec capabilities(t(), [LibTmux.Capabilities.option()]) ::
          {:ok, LibTmux.Capabilities.t()} | {:error, Error.t() | ExecutionError.t()}
  def capabilities(%__MODULE__{} = control, options \\ []),
    do: LibTmux.Capabilities.observe(control, options)

  @doc """
  Requests whole-epoch closure without claiming an operation or metadata slot.

  Repeated requests for the same closing or proven-retired generation return
  `:ok`. Success is a request or previously known retirement, not a cleanup
  acknowledgement. A replacement Manager or epoch is never followed.

  See the [worked example](supervised-control.html).
  """
  @spec request_close(t()) :: :ok | {:error, Error.t()}
  def request_close(%__MODULE__{} = control) do
    result =
      with {:ok, endpoint} <- current(control) do
        case Lifetime.status(control.lifetime) do
          %{generation: generation, phase: :retired} when generation == endpoint.generation ->
            :ok

          %{generation: 0, phase: :unknown} ->
            failure(:cleanup_unknown)

          _ ->
            res = Lifetime.revoke(control.lifetime, endpoint.generation)
            send(endpoint.manager, :wake)
            res
        end
      end

    case result do
      {:error, %Error{} = error} -> {:error, %{error | phase: :close, certainty: :unknown}}
      :ok -> :ok
    end
  end

  @doc """
  Requests epoch closure or raises the same structured error.

  See the [worked example](supervised-control.html).
  """
  @spec request_close!(t()) :: :ok
  def request_close!(control), do: unwrap(request_close(control))

  @doc """
  Requests closure and waits for proven retirement of the pinned epoch.

  `timeout` defaults to 5000ms. The original budget includes validation and
  retirement waiting. Closure still happens if the bounded metadata wait cannot
  be admitted. Timeout, overload or lost ownership reports unknown certainty;
  it never proves cleanup. `:ok` requires known native and actor retirement.

  The connection supervisor and retained records remain available for explicit
  reconnect and inspection. This does not stop the supervisor or roll back
  sibling effects.

  See the [worked example](advanced-execution.html).
  """
  @spec close(t(), [call_option()]) :: :ok | {:error, Error.t()}
  def close(%__MODULE__{} = control, options \\ []) do
    deadline = lifecycle_deadline(options)

    result =
      with :ok <- request_close(control),
           {:ok, endpoint} <- current(control) do
        case Lifetime.status(control.lifetime) do
          %{generation: generation, phase: :retired} when generation == endpoint.generation ->
            unexpired(deadline)

          _ ->
            Exchange.call(endpoint.inbox, endpoint.epoch, deadline, {:connection, :retired})
        end
      end

    lifecycle_result(result, :close)
  end

  @doc """
  Waits for retirement or raises the same structured error.

  See the [worked example](advanced-execution.html).
  """
  @spec close!(t(), [call_option()]) :: :ok
  def close!(control, options \\ []), do: unwrap(close(control, options))

  @doc """
  Explicitly obtains the ready epoch, starting a replacement only after retirement.

  A ready epoch returns itself. Call `close/2` first to require replacement.
  The default 5000ms budget covers metadata admission, retirement and startup.
  A successful reply pins the acknowledged endpoint even if it becomes stale
  before this caller resumes. It never follows a later view or replays work.
  Errors report unknown certainty about existing effects. Attachment counts
  include the control client; reconnect can attach one replacement client.

  See the [worked example](supervised-control.html).
  """
  @spec reconnect(t(), [call_option()]) :: {:ok, t()} | {:error, Error.t()}
  def reconnect(%__MODULE__{} = control, options \\ []) do
    deadline = lifecycle_deadline(options)

    result =
      with {:ok, endpoint} <- current(control),
           {:ok, acknowledged} <-
             Exchange.call(endpoint.inbox, endpoint.epoch, deadline, {:reconnect, nil}) do
        bind_reconnected(control, acknowledged)
      end

    lifecycle_result(result, :connect)
  end

  @doc """
  Obtains the ready epoch or raises the same structured error.

  See the [worked example](supervised-control.html).
  """
  @spec reconnect!(t(), [call_option()]) :: t()
  def reconnect!(control, options \\ []), do: unwrap(reconnect(control, options))

  defp bind_reconnected(control, acknowledged) do
    shared = [:manager, :pool, :records, :inbox, :waiter_inbox, :lifetime]
    original = control.endpoint

    epoch_matches =
      (acknowledged.generation == original.generation and acknowledged.epoch == original.epoch) or
        (acknowledged.generation == original.generation + 1 and
           acknowledged.epoch != original.epoch)

    if acknowledged.phase == :ready and epoch_matches and
         Map.take(acknowledged, shared) === Map.take(original, shared),
       do: {:ok, %{control | endpoint: acknowledged}},
       else: failure(:invalid_reply)
  end

  defp lifecycle_deadline(options) do
    entered_at = System.monotonic_time(:millisecond)
    options = Keyword.validate!(options, timeout: 5000)
    Deadline.new(options[:timeout], now: entered_at)
  end

  defp lifecycle_result(
         {:error, %Error{details: %{stage: :control_qualification}}} = result,
         :connect
       ),
       do: result

  defp lifecycle_result({:error, %Error{} = error}, phase),
    do: {:error, %{error | phase: phase, certainty: :unknown}}

  defp lifecycle_result(result, _phase), do: result

  defp publish(control, endpoint, lease, request, deadline) do
    with {:ok, ^endpoint} <- current(control),
         :ok <- ready(endpoint),
         {:ok, :reserved} <- Admission.state(endpoint.pool, lease),
         true <- Deadline.remaining(deadline) > 0 do
      send(endpoint.router, {:submit, endpoint.epoch, lease, request})
    end

    :ok
  end

  defp current(control) do
    with {:ok, endpoint} <- read(control.owner, control.view, control.lifetime) do
      if Map.drop(endpoint, [:phase, :births]) === Map.drop(control.endpoint, [:phase, :births]),
        do: {:ok, endpoint},
        else: failure(:stale_connection)
    end
  end

  defp read(owner, view, lifetime) do
    case :ets.info(view, :owner) do
      :undefined ->
        failure(:connection_lost)

      ^owner ->
        with [{:context, %{owner: ^owner, lifetime: ^lifetime}}] <- :ets.lookup(view, :context),
             [{:connection, %{lifetime: ^lifetime, manager: manager} = endpoint}] <-
               :ets.lookup(view, :connection),
             true <- Process.alive?(owner) and Process.alive?(manager) do
          {:ok, endpoint}
        else
          _ -> failure(:stale_connection)
        end

      _ ->
        failure(:wrong_connection)
    end
  rescue
    ArgumentError -> failure(:connection_lost)
  end

  defp terminal(control, endpoint, phase) do
    case :ets.lookup(control.view, :terminal) do
      [{:terminal, epoch, generation, diagnostic}]
      when epoch == endpoint.epoch and generation == endpoint.generation ->
        {:ok,
         if(is_nil(diagnostic) and phase in [:retired, :unknown],
           do: :unavailable,
           else: diagnostic
         )}

      [] ->
        {:ok, :unavailable}

      _ ->
        failure(:stale_connection)
    end
  rescue
    ArgumentError -> failure(:connection_lost)
  end

  defp ready(%{phase: :ready} = endpoint) do
    if Lifetime.allows_write?(endpoint.lifetime, endpoint.generation),
      do: :ok,
      else: failure(:stale_epoch)
  end

  defp ready(_endpoint), do: failure(:not_ready)

  defp unexpired(deadline),
    do: if(Deadline.remaining(deadline) > 0, do: :ok, else: failure(:timeout))

  defp failure(kind), do: {:error, %Error{kind: kind, phase: :admission, certainty: :no_write}}
  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, error}), do: raise(error)
  defp unwrap(:ok), do: :ok
end
