defmodule LibTmux.Control.Start do
  @moduledoc false
  alias LibTmux.{Control, Deadline, Error, Server}
  alias LibTmux.Control.{Bootstrap, ConnectionSupervisor, Lifetime, Qualification}
  alias LibTmux.Transport.Native.Protocol

  @enforce_keys [:options, :timeout, :target]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  def child_spec(options) do
    prepared = prepare(options)

    %{
      id: Control,
      start: {__MODULE__, :start_link, [prepared]},
      restart: :permanent,
      type: :supervisor,
      shutdown: 950
    }
  end

  def start(options, entered_at), do: open(prepare(options), entered_at)

  def start_link(%__MODULE__{} = prepared),
    do: open(prepared, System.monotonic_time(:millisecond))

  defp prepare(options) do
    options =
      Keyword.validate!(options, [
        :server,
        :session,
        :lane,
        timeout: 5000,
        capacity: 32,
        metadata_capacity: 32,
        waiter_capacity: 32,
        retention_ms: 60_000
      ])

    unless match?(%Server{}, options[:server]) and
             match?({:existing, session} when is_binary(session), options[:session]) and
             options[:lane] == :host_qualified,
           do:
             raise(
               ArgumentError,
               "control requires an explicit Server, existing session ID and host-qualified lane"
             )

    server = options[:server]
    {:existing, session} = options[:session]

    unless Server.valid_socket?(server),
      do:
        raise(
          ArgumentError,
          "control requires no socket, one socket name, or one bounded absolute NUL-free socket path"
        )

    timeout = options[:timeout]
    deadline(timeout, System.monotonic_time(:millisecond))

    _validated =
      Protocol.process(server.executable, Bootstrap.arguments(server, session),
        cwd: server.cwd,
        env: server.env,
        keep_tmux_context: Server.follows_tmux?(server)
      )

    settings =
      Keyword.take(options, [:capacity, :metadata_capacity, :waiter_capacity, :retention_ms])

    %{start: {ConnectionSupervisor, :start_link, [root_options]}} =
      ConnectionSupervisor.child_spec(
        settings ++
          [
            deadline: %Deadline{expires_at: 0},
            payload: <<>>,
            native_helper: Server.native_helper(server)
          ]
      )

    # Serialize once to detach sub-binaries from the caller. Explicit socket
    # selectors discard ambient tmux context before the factory retains it.
    env =
      if Server.follows_tmux?(server),
        do: server.env,
        else: Map.drop(server.env, ["TMUX", "TMUX_PANE"])

    target = :erlang.term_to_binary({%{server | env: env}, session})

    %__MODULE__{
      options: Keyword.delete(root_options, :deadline),
      timeout: timeout,
      target: target
    }
  end

  defp open(prepared, entered_at) do
    deadline = deadline(prepared.timeout, entered_at)
    lifetime = prepared.options[:lifetime]
    initial = Lifetime.status(lifetime)
    options = Keyword.put(prepared.options, :deadline, deadline)

    with {:ok, options} <- qualify(prepared.target, initial, options, deadline) do
      launch(options, initial, deadline)
    end
  end

  # A restarted child spec returns the existing lifetime's inert handle.
  # Reconnects in a live root reuse the already peer-bound native payload.
  defp qualify(target, %{generation: 0, phase: :retired}, options, deadline) do
    with {:ok, payload} <- payload({:target, target}, deadline) do
      {:ok, Keyword.put(options, :payload, payload)}
    end
  end

  defp qualify(target, _initial, options, _deadline),
    do: {:ok, Keyword.put(options, :payload, {:target, target})}

  # A replacement root resolves its saved target under the reconnect deadline.
  def payload({:target, target}, deadline) do
    {server, session} = :erlang.binary_to_term(target, [:safe])

    with {:ok, socket, identity} <- Qualification.target(server, deadline),
         :ok <- unexpired(deadline),
         args = [
           "--control-client",
           Integer.to_string(identity.pid),
           Integer.to_string(identity.start_ticks),
           socket,
           server.executable | Bootstrap.pinned_arguments(socket, session)
         ],
         {:ok, payload} <-
           Protocol.prepare_process(Server.native_helper(server), args,
             cwd: server.cwd,
             env: server.env,
             keep_tmux_context: Server.follows_tmux?(server)
           ) do
      {:ok, payload}
    else
      {:error, %Error{} = error} ->
        {:error,
         %{
           error
           | phase: :connect,
             certainty: :no_write,
             details: Map.put(error.details, :stage, :control_qualification)
         }}
    end
  end

  defp launch(options, initial, deadline) do
    case ConnectionSupervisor.start_link(options) do
      {:ok, root, descriptor} ->
        handoff(root, descriptor, initial, deadline)

      {:error, %Error{} = error} ->
        {:error, error}

      {:error, reason} ->
        failure(if(reason == :timeout, do: :timeout, else: :startup_failed))
    end
  end

  defp handoff(root, descriptor, initial, deadline) do
    try do
      result =
        with {:ok, provisional} <- Control.from_start_descriptor(descriptor),
             {:ok, control} <- ready_if_fresh(provisional, initial, deadline),
             :ok <- unexpired(deadline) do
          {:ok, root, control}
        end

      case result do
        {:ok, ^root, _control} ->
          result

        {:error, %Error{} = error} ->
          abort(root, descriptor.lifetime, initial.generation, deadline, error)
      end
    catch
      kind, reason ->
        ConnectionSupervisor.abort_start(root, descriptor.lifetime, deadline, initial.generation)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp ready_if_fresh(control, %{generation: 0, phase: :retired}, deadline),
    do: Control.await_ready(control, deadline)

  defp ready_if_fresh(control, _initial, _deadline), do: {:ok, control}

  defp abort(root, lifetime, generation, deadline, error) do
    {:error, cleanup} = ConnectionSupervisor.abort_start(root, lifetime, deadline, generation)

    {:error,
     %{
       error
       | phase: :connect,
         certainty: :unknown,
         details: Map.merge(error.details, cleanup.details)
     }}
  end

  defp deadline(timeout, entered_at) do
    unless is_integer(timeout) and timeout in 1..600_000 and is_integer(entered_at) and
             (entered_at + timeout) in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
           do:
             raise(
               ArgumentError,
               "control timeout must be 1..600000ms with a representable deadline"
             )

    Deadline.new(timeout, now: entered_at)
  end

  defp unexpired(deadline),
    do: if(Deadline.remaining(deadline) > 0, do: :ok, else: failure(:timeout))

  defp failure(kind),
    do:
      {:error,
       %Error{kind: kind, phase: :connect, certainty: :unknown, details: %{cleanup: :unknown}}}
end
