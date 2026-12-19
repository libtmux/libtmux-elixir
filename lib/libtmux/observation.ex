defmodule LibTmux.Observation do
  @moduledoc """
  Bounded live stream of tmux control-mode notifications and pane output.

  `Observation` attaches a dedicated non-mutating control client (`tmux -C
  attach-session -f ignore-size`) separate from `LibTmux.Control`'s qualified
  mutation lane. It never writes commands to control-client stdin, and avoids
  `attach-session -r` (`CLIENT_READONLY`) because tmux 3.8 rejects `send-keys`
  from other clients targeting a session with a read-only attached client.
  Register before performing an action whose events you need to observe, then
  read with a monotonic `{epoch, cursor}`.

  ## Examples

  ```elixir
  alias LibTmux.{Observation, Pane, Selection, Server, Snapshot}

  Server.with_owned(fn server ->
    %{id: sid} = Server.new_session!(server, "obs", command: {:argv, ["/bin/cat"]})
    pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()

    {:ok, obs} = Observation.start_link(server: server, session: sid, output_panes: [pane.id])
    {:ok, sub, cursor} = Observation.register(obs)
    :ok = Pane.send_text!(server, pane, "hello-obs\\n")
    {:ok, batch} = Observation.read(obs, sub, epoch: cursor.epoch, after: cursor.cursor, timeout: 2_000)
    :ok = Observation.stop(obs)
    batch.events
  end)
  ```

  ## Guarantees and limits

  - Ring storage is bounded by `max_events` (default `512`) and `max_bytes`
    (default `262_144`), charging both decoded `data` and notification `raw`
    payload bytes. When limits are exceeded, oldest events are evicted and
    subsequent reads report an explicit `gap` with `dropped_events`,
    `first_available`, and `requested_after`.
  - Subscriber notifications (`notify: pid`) are coalesced to one message per
    drain cycle so slow subscribers cannot suffer unbounded mailbox growth.
    Disconnects and parse errors also wake `notify: pid` subscribers.
  - Every subscriber is monitored (its registering process, or `notify:` PID
    when given); crashed subscribers are removed and their pending waiters
    replied with `:not_found`.
  - Each successful `reconnect/2` increments `epoch`, resets `seq` to `0`, and
    resets subscriber notification flags. A failed reconnect preserves the
    previous epoch's ring buffer. Passing an old `epoch:` to `read/3` returns
    `{:error, %LibTmux.Error{kind: :stale_epoch}}`.
  - Pane output decoding uses `LibTmux.Codec.decode_output/2`. Malformed or
    oversized `%output` / `%extended-output` payloads emit a `:decode_error`
    event (with `data: <<>>` and bounded `raw` payload) instead of silent drops.
    `raw` contains the notification payload after the `%name ` prefix.
  - When `output_panes: :none`, `Observation` attaches with
    `-f ignore-size,no-output` so tmux itself suppresses `%output` lines while
    keeping topology notifications. A list of pane IDs filters decoded output
    in Elixir.
  - `connect/2` probes `Probe.profile/2` and `ProcessIdentity.read/1` before
    attaching with `attach-session -f ignore-size[,no-output]` (separate step
    from socket open; use `LibTmux.Control` for pinned mutation identity).
  """

  use GenServer

  alias LibTmux.{Codec, Deadline, Error, ProcessIdentity, Protocol, Ref, Server}
  alias LibTmux.Server.Probe
  alias LibTmux.Transport.Native.Driver
  alias LibTmux.Transport.Native.Protocol, as: NativeProtocol

  @default_max_events 512
  @default_max_bytes 262_144
  @default_max_subscribers 32
  @default_limit 64
  @stop_timeout_ms 2_000

  @typedoc "A decoded control-mode event tagged with its connection epoch and sequence."
  @type event :: %{
          epoch: pos_integer(),
          seq: pos_integer(),
          kind: atom(),
          pane_id: String.t() | nil,
          data: binary(),
          raw: binary(),
          at: integer()
        }

  @typedoc "A monotonic cursor identifying an observation position within an epoch."
  @type cursor :: %{epoch: pos_integer(), cursor: non_neg_integer()}

  @typedoc "Explicit eviction report returned when requested events were dropped."
  @type gap :: %{
          dropped_events: pos_integer(),
          first_available: pos_integer(),
          requested_after: non_neg_integer()
        }

  @typedoc "Connection lifecycle state reported by `status/1` and `read/3`."
  @type conn_status :: :connecting | :connected | :disconnected

  @typedoc "Result returned by `read/3`."
  @type batch :: %{
          epoch: pos_integer(),
          cursor: non_neg_integer(),
          events: [event()],
          gap: gap() | nil,
          status: conn_status()
        }

  @typedoc "Public status summary returned by `status/1`."
  @type status :: %{
          status: conn_status(),
          epoch: pos_integer(),
          seq: non_neg_integer(),
          buffered_events: non_neg_integer(),
          buffered_bytes: non_neg_integer(),
          dropped_events: non_neg_integer(),
          dropped_bytes: non_neg_integer(),
          subscribers: non_neg_integer(),
          server_instance: String.t() | nil,
          last_error: Error.t() | nil
        }

  @typedoc "Options accepted by `start_link/1`."
  @type option ::
          {:server, Server.t()}
          | {:session, String.t() | Ref.t() | LibTmux.Session.t()}
          | {:output_panes, :all | :none | [String.t()]}
          | {:max_events, pos_integer()}
          | {:max_bytes, pos_integer()}
          | {:max_subscribers, pos_integer()}
          | {:name, GenServer.name()}
          | {:connect_timeout, pos_integer()}
          | {:native_helper, String.t() | nil}

  @typedoc "Options accepted by `register/2`."
  @type register_option :: {:notify, pid() | nil} | {:owner, pid() | nil}

  @typedoc "Options accepted by `read/3`."
  @type read_option ::
          {:epoch, pos_integer()}
          | {:after, non_neg_integer()}
          | {:limit, pos_integer()}
          | {:timeout, non_neg_integer()}

  @doc "Returns a supervision child specification."
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(options) do
    %{
      id: Keyword.get(options, :name, __MODULE__),
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary,
      shutdown: @stop_timeout_ms + 500
    }
  end

  @doc "Starts a supervised read-only control-mode observation process."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) when is_list(options) do
    {gen_opts, opts} =
      case Keyword.pop(options, :name) do
        {nil, rest} -> {[], rest}
        {name, rest} -> {[name: name], rest}
      end

    GenServer.start(__MODULE__, {self(), opts}, gen_opts)
  end

  @doc "Stops the observation process and retires its native control client."
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(obs, timeout \\ 5_000), do: GenServer.stop(obs, :normal, timeout)

  @doc """
  Registers a subscriber before actions occur and returns its initial cursor.

  Pass `notify: pid` to receive a single coalesced `{LibTmux.Observation, obs, :available}`
  message whenever new events arrive or the connection disconnects, until
  `read/3` drains them. Pass `owner: pid` to monitor a long-lived owner process
  instead of the calling worker.
  """
  @spec register(GenServer.server(), [register_option()]) ::
          {:ok, reference(), cursor()} | {:error, Error.t()}
  def register(obs, options \\ []) when is_list(options) do
    opts = Keyword.validate!(options, notify: nil, owner: nil)
    notify = opts[:notify]
    owner = opts[:owner]

    if notify != nil and not is_pid(notify) do
      raise ArgumentError, "notify must be a PID or nil"
    end

    if owner != nil and not is_pid(owner) do
      raise ArgumentError, "owner must be a PID or nil"
    end

    GenServer.call(obs, {:register, notify, owner})
  end

  @doc "Removes a previously registered subscriber and cancels any pending read waiters."
  @spec unregister(GenServer.server(), reference()) :: :ok
  def unregister(obs, sub_id) when is_reference(sub_id) do
    GenServer.call(obs, {:unregister, sub_id})
  end

  @doc """
  Reads buffered events after `after:` cursor, optionally waiting up to `timeout:` ms.

  When `epoch:` is supplied and differs from the observation's current epoch,
  returns `{:error, %LibTmux.Error{kind: :stale_epoch}}` immediately so callers
  never stall waiting on an old epoch's sequence number. Returns an explicit
  `gap` map when older events were evicted before this read.
  """
  @spec read(GenServer.server(), reference(), [read_option()]) ::
          {:ok, batch()} | {:error, Error.t()}
  def read(obs, sub_id, options \\ []) when is_reference(sub_id) and is_list(options) do
    opts = Keyword.validate!(options, epoch: nil, after: 0, limit: @default_limit, timeout: 0)
    epoch = opts[:epoch]
    after_seq = opts[:after]
    limit = opts[:limit]
    timeout = opts[:timeout]

    unless is_nil(epoch) or (is_integer(epoch) and epoch > 0),
      do: raise(ArgumentError, "epoch must be a positive integer or nil")

    unless is_integer(after_seq) and after_seq >= 0,
      do: raise(ArgumentError, "after must be a non-negative integer")

    unless is_integer(limit) and limit > 0,
      do: raise(ArgumentError, "limit must be a positive integer")

    unless is_integer(timeout) and timeout in 0..30_000,
      do: raise(ArgumentError, "timeout must be an integer in 0..30_000")

    call_timeout = if timeout == 0, do: 5_000, else: timeout + 2_000
    GenServer.call(obs, {:read, sub_id, epoch, after_seq, limit, timeout}, call_timeout)
  end

  @doc "Returns the current connection, buffer, drop, and subscriber status without I/O."
  @spec status(GenServer.server()) :: status()
  def status(obs), do: GenServer.call(obs, :status)

  @doc """
  Retires the current control client, increments `epoch`, and reconnects.

  On failure, the previous epoch's ring buffer and cursor remain intact so
  callers can still drain buffered events before retrying.
  """
  @spec reconnect(GenServer.server(), [{:timeout, pos_integer()}]) ::
          {:ok, cursor()} | {:error, Error.t()}
  def reconnect(obs, options \\ []) when is_list(options) do
    opts = Keyword.validate!(options, timeout: 5_000)
    timeout = opts[:timeout]

    unless is_integer(timeout) and timeout in 1..600_000,
      do: raise(ArgumentError, "timeout must be an integer in 1..600_000")

    GenServer.call(obs, {:reconnect, timeout}, timeout + @stop_timeout_ms + 3_000)
  end

  @doc false
  def decode_notification(name, payload, output_panes \\ :all, max_bytes \\ 65_536)

  def decode_notification(:output, payload, output_panes, max_bytes) do
    case :binary.split(payload, " ") do
      [<<"%", _::binary>> = pane_id, encoded] ->
        if pane_allowed?(pane_id, output_panes) do
          case Codec.decode_output(encoded, max_bytes: max_bytes) do
            {:ok, bytes} -> {:ok, %{kind: :output, pane_id: pane_id, data: bytes}}
            {:error, _} -> {:ok, %{kind: :decode_error, pane_id: pane_id, data: <<>>}}
          end
        else
          :skip
        end

      _ ->
        {:ok, %{kind: :decode_error, pane_id: nil, data: <<>>}}
    end
  end

  def decode_notification(:extended_output, payload, output_panes, max_bytes) do
    with [header, encoded] <- :binary.split(payload, " : "),
         [<<"%", _::binary>> = pane_id | _rest] <- :binary.split(header, " ", [:global]) do
      if pane_allowed?(pane_id, output_panes) do
        case Codec.decode_output(encoded, max_bytes: max_bytes) do
          {:ok, bytes} -> {:ok, %{kind: :extended_output, pane_id: pane_id, data: bytes}}
          {:error, _} -> {:ok, %{kind: :decode_error, pane_id: pane_id, data: <<>>}}
        end
      else
        :skip
      end
    else
      _ -> {:ok, %{kind: :decode_error, pane_id: nil, data: <<>>}}
    end
  end

  def decode_notification(name, payload, _output_panes, _max_bytes) when is_atom(name) do
    pane_id =
      case :binary.split(payload, " ", [:global]) do
        [<<"%", _::binary>> = id | _] -> id
        _ -> nil
      end

    {:ok, %{kind: name, pane_id: pane_id, data: payload}}
  end

  @doc false
  def ring_new(max_events, max_bytes) do
    %{
      queue: :queue.new(),
      count: 0,
      bytes: 0,
      seq: 0,
      oldest_seq: 1,
      dropped_events: 0,
      dropped_bytes: 0,
      max_events: max_events,
      max_bytes: max_bytes
    }
  end

  @doc false
  def ring_push(ring, epoch, item) do
    seq = ring.seq + 1
    size = byte_size(item.data) + byte_size(item.raw)

    event = %{
      epoch: epoch,
      seq: seq,
      kind: item.kind,
      pane_id: item.pane_id,
      data: item.data,
      raw: item.raw,
      at: System.monotonic_time(:millisecond)
    }

    ring = %{
      ring
      | queue: :queue.in({seq, size, event}, ring.queue),
        count: ring.count + 1,
        bytes: ring.bytes + size,
        seq: seq
    }

    evict(ring)
  end

  @doc false
  def ring_read(ring, after_seq, limit) do
    requested_after = min(max(after_seq, 0), ring.seq)
    first_available = ring.oldest_seq

    gap =
      if requested_after + 1 < first_available and ring.dropped_events > 0 do
        %{
          dropped_events: first_available - (requested_after + 1),
          first_available: first_available,
          requested_after: requested_after
        }
      else
        nil
      end

    events =
      ring.queue
      |> :queue.to_list()
      |> Enum.reduce([], fn {seq, _size, ev}, acc ->
        if seq > requested_after, do: [ev | acc], else: acc
      end)
      |> Enum.reverse()
      |> Enum.take(limit)

    next_cursor =
      case List.last(events) do
        nil -> max(requested_after, min(ring.seq, max(first_available - 1, 0)))
        last -> last.seq
      end

    {events, next_cursor, gap}
  end

  defp evict(ring) do
    if ring.count > ring.max_events or (ring.bytes > ring.max_bytes and ring.count > 0) do
      {{:value, {seq, size, _ev}}, rest} = :queue.out(ring.queue)

      evict(%{
        ring
        | queue: rest,
          count: ring.count - 1,
          bytes: ring.bytes - size,
          oldest_seq: seq + 1,
          dropped_events: ring.dropped_events + 1,
          dropped_bytes: ring.dropped_bytes + size
      })
    else
      ring
    end
  end

  defp pane_allowed?(_pane_id, :all), do: true
  defp pane_allowed?(_pane_id, :none), do: false
  defp pane_allowed?(pane_id, list) when is_list(list), do: pane_id in list

  defp validate_output_panes!(:all), do: :all
  defp validate_output_panes!(:none), do: :none

  defp validate_output_panes!(list) when is_list(list) do
    unless Enum.all?(list, &(is_binary(&1) and String.starts_with?(&1, "%"))),
      do: raise(ArgumentError, "output_panes must be :all, :none, or a list of pane IDs")

    list
  end

  defp validate_output_panes!(_),
    do: raise(ArgumentError, "output_panes must be :all, :none, or a list of pane IDs")

  # GenServer callbacks

  @impl true
  def init({caller, options}) do
    Process.flag(:trap_exit, true)

    opts =
      Keyword.validate!(options, [
        :server,
        :session,
        output_panes: :all,
        max_events: @default_max_events,
        max_bytes: @default_max_bytes,
        max_subscribers: @default_max_subscribers,
        connect_timeout: 5_000,
        native_helper: nil
      ])

    server = Keyword.fetch!(opts, :server)
    session_target = Keyword.fetch!(opts, :session)
    output_panes = validate_output_panes!(opts[:output_panes])
    max_events = opts[:max_events]
    max_bytes = opts[:max_bytes]
    max_subs = opts[:max_subscribers]
    connect_timeout = opts[:connect_timeout]

    unless is_integer(max_events) and max_events > 0 and is_integer(max_bytes) and max_bytes > 0 and
             is_integer(max_subs) and max_subs > 0 and
             is_integer(connect_timeout) and connect_timeout in 1..600_000,
           do: raise(ArgumentError, "observation limits and timeouts must be positive integers")

    state = %{
      owner: caller,
      server: server,
      session_target: session_target,
      output_panes: output_panes,
      max_subscribers: max_subs,
      native_helper: opts[:native_helper],
      ring: ring_new(max_events, max_bytes),
      parser: nil,
      epoch: 0,
      status: :disconnected,
      server_instance: nil,
      last_error: nil,
      port: nil,
      subscribers: %{},
      waiters: []
    }

    case connect(state, connect_timeout) do
      {:ok, connected} ->
        Process.link(caller)
        {:ok, connected}

      {:error, error} ->
        {:stop, error}
    end
  end

  @impl true
  def handle_call({:register, notify, owner}, {caller_pid, _tag}, state) do
    if map_size(state.subscribers) >= state.max_subscribers do
      {:reply,
       {:error,
        %Error{
          kind: :resource_limit,
          phase: :admission,
          certainty: :no_write,
          details: %{reason: :max_subscribers}
        }}, state}
    else
      sub_id = make_ref()
      watched = owner || notify || caller_pid
      monitor = Process.monitor(watched)
      sub = %{notify: notify, monitor: monitor, notified: false}
      cursor = %{epoch: state.epoch, cursor: state.ring.seq}
      {:reply, {:ok, sub_id, cursor}, put_in(state.subscribers[sub_id], sub)}
    end
  end

  def handle_call({:unregister, sub_id}, _from, state) do
    {:reply, :ok, remove_subscriber(state, sub_id)}
  end

  def handle_call({:read, sub_id, epoch, after_seq, limit, timeout}, from, state) do
    cond do
      not Map.has_key?(state.subscribers, sub_id) ->
        {:reply, {:error, %Error{kind: :not_found, phase: :validation, certainty: :no_write}},
         state}

      epoch != nil and epoch != state.epoch ->
        {:reply,
         {:error,
          %Error{
            kind: :stale_epoch,
            phase: :validation,
            certainty: :no_write,
            details: %{epoch: state.epoch, requested_epoch: epoch}
          }}, state}

      true ->
        sub = Map.fetch!(state.subscribers, sub_id)
        {events, next_cursor, gap} = ring_read(state.ring, after_seq, limit)
        state = put_in(state.subscribers[sub_id], %{sub | notified: false})

        if events != [] or gap != nil or timeout == 0 or state.status == :disconnected do
          batch = %{
            epoch: state.epoch,
            cursor: next_cursor,
            events: events,
            gap: gap,
            status: state.status
          }

          {:reply, {:ok, batch}, state}
        else
          token = make_ref()
          timer = Process.send_after(self(), {:waiter_timeout, token}, timeout)

          waiter = %{
            token: token,
            from: from,
            sub_id: sub_id,
            after_seq: after_seq,
            limit: limit,
            timer: timer
          }

          {:noreply, %{state | waiters: [waiter | state.waiters]}}
        end
    end
  end

  def handle_call(:status, _from, state) do
    reply = %{
      status: state.status,
      epoch: state.epoch,
      seq: state.ring.seq,
      buffered_events: state.ring.count,
      buffered_bytes: state.ring.bytes,
      dropped_events: state.ring.dropped_events,
      dropped_bytes: state.ring.dropped_bytes,
      subscribers: map_size(state.subscribers),
      server_instance: state.server_instance,
      last_error: state.last_error
    }

    {:reply, reply, state}
  end

  def handle_call({:reconnect, timeout}, _from, state) do
    disconnected = disconnect(state, nil, false)

    case connect(disconnected, timeout) do
      {:ok, connected} ->
        reset_subs =
          Map.new(connected.subscribers, fn {id, sub} -> {id, %{sub | notified: false}} end)

        fresh_ring = ring_new(connected.ring.max_events, connected.ring.max_bytes)
        connected = %{connected | ring: fresh_ring, subscribers: reset_subs}
        cursor = %{epoch: connected.epoch, cursor: connected.ring.seq}
        {:reply, {:ok, cursor}, connected}

      {:error, error} ->
        failed = %{disconnected | status: :disconnected, last_error: error}
        {:reply, {:error, error}, failed |> notify_subscribers(true) |> flush_waiters(true)}
    end
  end

  @impl true
  def handle_info({port, {:data, frame}}, %{port: port} = state) when is_port(port) do
    case NativeProtocol.decode(frame) do
      {:ok, {:started, _pid}} ->
        state = %{state | status: :connected}
        {:noreply, grant_credits(state, [:stdout, :stderr])}

      {:ok, {:data, :stdout, bytes}} ->
        state = ingest(state, bytes)
        {:noreply, maybe_grant_credit(state, :stdout)}

      {:ok, {:data, :stderr, _bytes}} ->
        {:noreply, maybe_grant_credit(state, :stderr)}

      {:ok, {:eof, :stdout}} ->
        {:noreply, disconnect(state, nil, true)}

      {:ok, {:eof, :stderr}} ->
        {:noreply, state}

      {:ok, {:terminal, _reason, _status}} ->
        _sent = ack_terminal(port)
        {:noreply, disconnect(state, nil, true, false)}

      {:ok, {:failed, kind, errno}} ->
        _sent = ack_terminal(port)

        err = %Error{
          kind: :transport_unavailable,
          phase: :connect,
          details: %{kind: kind, errno: errno}
        }

        {:noreply, disconnect(state, err, true, false)}

      {:ok, _other} ->
        {:noreply, state}

      {:error, error} ->
        {:noreply, disconnect(state, error, true)}
    end
  end

  def handle_info({port, {:exit_status, _status}}, %{port: port} = state) when is_port(port) do
    {:noreply, disconnect(%{state | port: nil}, nil, true)}
  end

  def handle_info({:waiter_timeout, token}, state) do
    case Enum.split_with(state.waiters, &(&1.token == token)) do
      {[waiter], rest} ->
        {events, next_cursor, gap} = ring_read(state.ring, waiter.after_seq, waiter.limit)

        GenServer.reply(
          waiter.from,
          {:ok,
           %{
             epoch: state.epoch,
             cursor: next_cursor,
             events: events,
             gap: gap,
             status: state.status
           }}
        )

        {:noreply, %{state | waiters: rest}}

      {[], _} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.subscribers, fn {_id, sub} -> sub.monitor == monitor end) do
      {sub_id, _sub} -> {:noreply, remove_subscriber(state, sub_id)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, owner, reason}, %{owner: owner} = state) when reason != :normal do
    {:stop, reason, state}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state) when is_port(port) do
    {:noreply, disconnect(%{state | port: nil}, nil, true, false)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = disconnect(state, nil, false)
    :ok
  end

  defp grant_credits(state, streams) do
    Enum.reduce(streams, state, fn stream, acc -> maybe_grant_credit(acc, stream) end)
  end

  defp maybe_grant_credit(%{status: status, port: port} = state, stream)
       when status in [:connecting, :connected] and is_port(port) do
    if Driver.command(port, NativeProtocol.read_frame(stream, 8_192)) do
      state
    else
      err = %Error{kind: :port_busy, phase: :capture, details: %{stream: stream}}
      disconnect(state, err, true)
    end
  end

  defp maybe_grant_credit(state, _stream), do: state

  defp ack_terminal(port) when is_port(port) do
    Driver.command(port, NativeProtocol.terminal_ack_frame())
  end

  defp connect(state, timeout) do
    deadline = Deadline.new(timeout)

    with {:ok, session_id} <- resolve_session(state.session_target, state.server, deadline),
         {:ok, _release, pid} <- Probe.profile(state.server, deadline),
         {:ok, instance} <- ProcessIdentity.read(pid),
         :ok <- validate_session_instance(state.session_target, instance),
         {:ok, payload} <-
           NativeProtocol.prepare_process(
             state.server.executable,
             ["-N", "-u" | Server.socket_arguments(state.server)] ++
               ["-C", "attach-session", "-f", client_flags(state.output_panes), "-t", session_id],
             cwd: state.server.cwd,
             env: state.server.env,
             keep_tmux_context: Server.follows_tmux?(state.server)
           ),
         {:ok, port} <- Driver.open(native_helper: state.native_helper) do
      open_frame = NativeProtocol.open_frame(payload, input: :open, timeout: 0)

      if Driver.command(port, open_frame) do
        parser =
          Protocol.new(
            max_chunk_bytes: 8_192,
            max_line_bytes: 65_536,
            max_frame_bytes: 65_536,
            max_frame_lines: 1_024,
            max_events: 256
          )

        {:ok,
         %{
           state
           | port: port,
             parser: parser,
             epoch: state.epoch + 1,
             status: :connecting,
             server_instance: instance,
             last_error: nil
         }}
      else
        Driver.close(port)
        {:error, %Error{kind: :transport_unavailable, phase: :connect, certainty: :no_write}}
      end
    end
  end

  defp disconnect(state, error, notify?, send_stop? \\ true) do
    if is_port(state.port) do
      if send_stop?, do: _sent = Driver.command(state.port, NativeProtocol.stop_frame())
      await_exit(state.port, Deadline.new(@stop_timeout_ms))
      Driver.close(state.port)
    end

    state = %{state | port: nil, status: :disconnected, last_error: error || state.last_error}
    state = if notify?, do: notify_subscribers(state, true), else: state
    flush_waiters(state, true)
  end

  defp await_exit(port, deadline) do
    remaining = Deadline.remaining(deadline)

    if remaining > 0 do
      receive do
        {^port, {:exit_status, _status}} ->
          :ok

        {^port, {:data, frame}} ->
          case NativeProtocol.decode(frame) do
            {:ok, {:terminal, _, _}} ->
              _sent = Driver.command(port, NativeProtocol.terminal_ack_frame())
              await_exit(port, deadline)

            {:ok, {:failed, _, _}} ->
              _sent = Driver.command(port, NativeProtocol.terminal_ack_frame())
              await_exit(port, deadline)

            _ ->
              await_exit(port, deadline)
          end
      after
        remaining -> :ok
      end
    else
      :ok
    end
  end

  defp ingest(state, bytes) do
    case Protocol.feed(state.parser, bytes) do
      {:ok, events, parser} ->
        state = %{state | parser: parser}
        state = Enum.reduce(events, state, &record_event(&2, &1))
        state |> notify_subscribers(false) |> flush_waiters(false)

      {:error, error} ->
        state = Enum.reduce(error.details.events, state, &record_event(&2, &1))
        disconnect(state, error, true)
    end
  end

  defp record_event(state, {:notification, name, payload}) do
    case decode_notification(name, payload, state.output_panes, state.ring.max_bytes) do
      {:ok, item} ->
        ring = ring_push(state.ring, state.epoch, Map.put(item, :raw, payload))
        %{state | ring: ring}

      :skip ->
        state
    end
  end

  defp record_event(state, _other), do: state

  defp notify_subscribers(state, force?) do
    if not force? and state.ring.count == 0 do
      state
    else
      subs =
        Map.new(state.subscribers, fn {id, sub} ->
          if is_pid(sub.notify) and not sub.notified do
            send(sub.notify, {__MODULE__, self(), :available})
            {id, %{sub | notified: true}}
          else
            {id, sub}
          end
        end)

      %{state | subscribers: subs}
    end
  end

  defp flush_waiters(state, disconnected?) do
    {ready, pending} =
      Enum.split_with(state.waiters, fn waiter ->
        {events, _cursor, gap} = ring_read(state.ring, waiter.after_seq, waiter.limit)
        disconnected? or events != [] or gap != nil
      end)

    Enum.each(ready, fn waiter ->
      _ = Process.cancel_timer(waiter.timer)
      {events, next_cursor, gap} = ring_read(state.ring, waiter.after_seq, waiter.limit)

      GenServer.reply(
        waiter.from,
        {:ok,
         %{
           epoch: state.epoch,
           cursor: next_cursor,
           events: events,
           gap: gap,
           status: state.status
         }}
      )
    end)

    %{state | waiters: pending}
  end

  defp remove_subscriber(state, sub_id) do
    {gone, keep} = Enum.split_with(state.waiters, &(&1.sub_id == sub_id))

    Enum.each(gone, fn waiter ->
      _ = Process.cancel_timer(waiter.timer)
      GenServer.reply(waiter.from, {:error, %Error{kind: :not_found, phase: :validation}})
    end)

    case Map.pop(state.subscribers, sub_id) do
      {nil, _} ->
        %{state | waiters: keep}

      {sub, rest} ->
        if is_reference(sub.monitor), do: Process.demonitor(sub.monitor, [:flush])
        %{state | subscribers: rest, waiters: keep}
    end
  end

  defp client_flags(:none), do: "ignore-size,no-output"
  defp client_flags(_), do: "ignore-size"

  defp resolve_session(%LibTmux.Session{id: id}, _server, _deadline), do: {:ok, id}
  defp resolve_session(%Ref{entity: :session, id: id}, _server, _deadline), do: {:ok, id}

  defp resolve_session(id, _server, _deadline) when is_binary(id) do
    case Ref.new(:session, id, "obs") do
      {:ok, _} ->
        {:ok, id}

      {:error, _} ->
        {:error, %Error{kind: :invalid_target, phase: :validation, certainty: :no_write}}
    end
  end

  defp resolve_session(_other, _server, _deadline),
    do: {:error, %Error{kind: :invalid_target, phase: :validation, certainty: :no_write}}

  defp validate_session_instance(%LibTmux.Session{server_instance: expected}, actual) do
    if expected == actual,
      do: :ok,
      else: {:error, %Error{kind: :stale_target, phase: :connect, certainty: :no_write}}
  end

  defp validate_session_instance(%Ref{} = ref, actual), do: Ref.validate(ref, actual)
  defp validate_session_instance(_id, _actual), do: :ok
end
