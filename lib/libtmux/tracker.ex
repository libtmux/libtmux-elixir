defmodule LibTmux.Tracker do
  @moduledoc """
  Optional supervised owner of a retained `LibTmux.Snapshot`.

  Reads (`snapshot/1` and `status/1`) come from a `:protected` ETS table and
  perform zero tmux I/O. Pass a tracker PID/name, or cache `table/1` once so
  hot-path readers skip even the initial `GenServer.call/2`.

  ## Examples

  ```elixir
  alias LibTmux.{Server, Snapshot, Tracker}

  Server.with_owned(fn server ->
    Server.new_session!(server, "trk", command: {:argv, ["/bin/cat"]})
    {:ok, tracker} = Tracker.start_link(server: server, auto_refresh: false)
    {:ok, snap, status} = Tracker.refresh(tracker)
    true = status.state == :ready
    true = length(Enum.to_list(Snapshot.sessions(snap))) == 1
    :ok = Tracker.stop(tracker)
  end)
  ```

  ## Guarantees and limits

  - Reuses `LibTmux.Snapshot` directly; defines no separate graph type.
  - Status reports `:loading`, `:ready`, `:stale`, or `:disconnected`, along
    with `epoch`, `server_instance`, `updated_at`, `last_error`,
    `fallback_polling`, and `pane_exit_reporting`.
  - Every refresh task carries its starting `epoch`. Calling `advance_epoch/1`
    or reconnecting increments `epoch`, replies `{:error, %LibTmux.Error{kind: :stale_epoch}}`
    to superseded waiters, and discards late results from earlier epochs.
  - When `auto_fallback_poll: true` (default), `Tracker` probes
    `LibTmux.Server.capabilities/2` and enables bounded fallback polling only
    when `pane_exit_reporting` is not `:qualified` (for example, Linux tmux
    builds before 3.6 linked with `libutempter`).
  - All refreshes are bounded by `timeout` (default `5_000` ms) and `budgets`.
  - Failing to attach an explicit `observation:` or `session:` fails `start_link/1`
    with the underlying error instead of running silently detached.
  """

  use GenServer

  alias LibTmux.{Capture, Error, Observation, Query, Server, Snapshot}

  @default_refresh_timeout 5_000
  @default_fallback_poll_ms 1_000
  @max_drain_batches 16
  @drain_limit 128

  @topo_notifications MapSet.new([
                        :window_add,
                        :window_close,
                        :window_renamed,
                        :layout_change,
                        :window_pane_changed,
                        :session_changed,
                        :session_renamed,
                        :session_window_changed,
                        :sessions_changed,
                        :unlinked_window_add,
                        :unlinked_window_close,
                        :unlinked_window_renamed,
                        :client_detached,
                        :client_session_changed,
                        :exit
                      ])

  @typedoc "Lifecycle freshness state of the retained snapshot."
  @type state :: :loading | :ready | :stale | :disconnected

  @typedoc "Observed status metadata stored alongside the retained snapshot."
  @type status :: %{
          state: state(),
          epoch: pos_integer(),
          server_instance: String.t() | nil,
          updated_at: integer() | nil,
          last_error: Error.t() | nil,
          fallback_polling: boolean(),
          pane_exit_reporting: :qualified | :unverified | :unknown
        }

  @typedoc "Options accepted by `start_link/1`."
  @type option ::
          {:server, Server.t()}
          | {:query, Query.t() | nil}
          | {:observation, GenServer.server() | nil}
          | {:session, String.t() | LibTmux.Ref.t() | LibTmux.Session.t() | nil}
          | {:budgets, [Capture.option()]}
          | {:auto_refresh, boolean()}
          | {:auto_fallback_poll, boolean()}
          | {:fallback_poll_ms, pos_integer()}
          | {:pane_exit_reporting, :qualified | :unverified | nil}
          | {:name, GenServer.name()}

  @typedoc "A tracker process PID, registered name, or ETS table handle returned by `table/1`."
  @type handle :: GenServer.server() | :ets.table()

  @doc "Returns a supervision child specification."
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(options) do
    %{
      id: Keyword.get(options, :name, __MODULE__),
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary,
      shutdown: 5_000
    }
  end

  @doc "Starts a supervised snapshot tracker."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) when is_list(options) do
    {gen_opts, opts} =
      case Keyword.pop(options, :name) do
        {nil, rest} -> {[], rest}
        {name, rest} -> {[name: name], rest}
      end

    GenServer.start(__MODULE__, {self(), opts}, gen_opts)
  end

  @doc "Stops the tracker and cleans up any owned observation process and refresh task."
  @spec stop(GenServer.server(), timeout()) :: :ok
  def stop(tracker, timeout \\ 5_000), do: GenServer.stop(tracker, :normal, timeout)

  @doc """
  Returns the `:protected` ETS table backing zero-I/O reads.

  Callers may cache this reference once to read `snapshot/1` and `status/1`
  without calling through the `Tracker` process on every read.
  """
  @spec table(GenServer.server()) :: :ets.table()
  def table(tracker), do: GenServer.call(tracker, :table)

  @doc """
  Reads the retained `LibTmux.Snapshot` and `t:status/0` with zero tmux I/O.

  Returns `{:error, %LibTmux.Error{kind: :not_ready}}` while still `:loading`
  with no retained snapshot. Once populated, returns `{:ok, snapshot, status}`
  even when `status.state` is `:stale` or `:disconnected`.
  """
  @spec snapshot(handle()) :: {:ok, Snapshot.t(), status()} | {:error, Error.t()}
  def snapshot(tracker) do
    case lookup_current(tracker) do
      {:ok, [{:current, nil, _status}]} ->
        {:error, %Error{kind: :not_ready, phase: :capture, certainty: :no_write}}

      {:ok, [{:current, %Snapshot{} = snap, status}]} ->
        {:ok, snap, status}

      {:ok, []} ->
        {:error, %Error{kind: :not_ready, phase: :capture, certainty: :no_write}}

      :unavailable ->
        {:error, %Error{kind: :not_ready, phase: :capture, certainty: :no_write}}
    end
  end

  @doc "Reads the current `t:status/0` with zero tmux I/O."
  @spec status(handle()) :: status()
  def status(tracker) do
    case lookup_current(tracker) do
      {:ok, [{:current, _snap, status}]} -> status
      {:ok, []} -> initial_status(1, false, :unknown)
      :unavailable -> %{initial_status(1, false, :unknown) | state: :disconnected}
    end
  end

  @doc "Performs an explicit bounded refresh and waits for its result."
  @spec refresh(GenServer.server(), [Capture.option()]) ::
          {:ok, Snapshot.t(), status()} | {:error, Error.t()}
  def refresh(tracker, options \\ []) when is_list(options) do
    timeout = Keyword.get(options, :timeout, @default_refresh_timeout)
    GenServer.call(tracker, {:refresh, options}, timeout + 2_000)
  end

  @doc "Increments the connection epoch so late in-flight refresh results are ignored."
  @spec advance_epoch(GenServer.server()) :: pos_integer()
  def advance_epoch(tracker), do: GenServer.call(tracker, :advance_epoch)

  @doc false
  def submit_refresh_result(tracker, epoch, result) do
    GenServer.call(tracker, {:apply_result, epoch, result})
  end

  defp lookup_current(table) when is_reference(table) do
    try do
      {:ok, :ets.lookup(table, :current)}
    rescue
      ArgumentError -> :unavailable
    end
  end

  defp lookup_current(tracker) do
    try do
      table = GenServer.call(tracker, :table)
      lookup_current(table)
    catch
      :exit, _reason -> :unavailable
    end
  end

  # GenServer callbacks

  @impl true
  def init({caller, options}) do
    Process.flag(:trap_exit, true)

    opts =
      Keyword.validate!(options, [
        :server,
        query: nil,
        observation: nil,
        session: nil,
        budgets: [],
        auto_refresh: true,
        auto_fallback_poll: true,
        fallback_poll_ms: @default_fallback_poll_ms,
        pane_exit_reporting: nil
      ])

    server = Keyword.fetch!(opts, :server)
    poll_ms = opts[:fallback_poll_ms]

    unless is_integer(poll_ms) and poll_ms > 0,
      do: raise(ArgumentError, "fallback_poll_ms must be a positive integer")

    case attach_observation(opts[:observation], opts[:session], server) do
      {:ok, {obs, owns_obs?, obs_mon, sub_id, obs_epoch, cursor}} ->
        table = :ets.new(__MODULE__, [:set, :protected, {:read_concurrency, true}])

        {exit_state, fallback_polling} =
          detect_fallback(server, opts[:pane_exit_reporting], opts[:auto_fallback_poll])

        status = initial_status(1, fallback_polling, exit_state)
        :ets.insert(table, {:current, nil, status})

        state = %{
          owner: caller,
          table: table,
          server: server,
          query: opts[:query],
          budgets: opts[:budgets],
          snapshot: nil,
          status: status,
          epoch: 1,
          in_flight: nil,
          waiters: [],
          observation: obs,
          owns_observation: owns_obs?,
          obs_monitor: obs_mon,
          sub_id: sub_id,
          obs_epoch: obs_epoch,
          obs_cursor: cursor,
          fallback_poll_ms: poll_ms,
          fallback_timer: nil,
          refresh_pending: false
        }

        state = if fallback_polling, do: schedule_fallback(state), else: state
        state = if opts[:auto_refresh], do: start_refresh(state, []), else: state

        Process.link(caller)
        {:ok, state}

      {:error, error} ->
        {:stop, error}
    end
  end

  @impl true
  def handle_call(:table, _from, state), do: {:reply, state.table, state}

  def handle_call(:advance_epoch, _from, state) do
    epoch = state.epoch + 1
    next_state = if(state.snapshot, do: :stale, else: :loading)
    status = %{state.status | epoch: epoch, state: next_state}
    state = cancel_in_flight(%{state | epoch: epoch, status: status, refresh_pending: false})
    publish(state)

    stale_error = %Error{kind: :stale_epoch, phase: :capture, certainty: :no_write}
    state = reply_waiters(state, {:error, stale_error})
    {:reply, epoch, state}
  end

  def handle_call({:refresh, options}, from, state) do
    state =
      case state.in_flight do
        nil -> start_refresh(state, options)
        _ -> state
      end

    {:noreply, %{state | waiters: [from | state.waiters]}}
  end

  def handle_call({:apply_result, epoch, result}, _from, state) do
    if epoch == state.epoch do
      state = apply_refresh_result(state, result)
      {:reply, :applied, state}
    else
      {:reply, :stale_epoch, state}
    end
  end

  @impl true
  def handle_info({ref, result}, %{in_flight: %{ref: ref, epoch: epoch}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | in_flight: nil}

    state =
      if epoch == state.epoch do
        apply_refresh_result(state, result)
      else
        stale_error = %Error{kind: :stale_epoch, phase: :capture, certainty: :no_write}
        reply_waiters(state, {:error, stale_error})
      end

    {:noreply, maybe_start_pending(state)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{in_flight: %{ref: ref, epoch: epoch}} = state
      ) do
    state = %{state | in_flight: nil}

    state =
      if epoch == state.epoch do
        error = %Error{
          kind: :connection_lost,
          phase: :capture,
          details: %{reason: reason}
        }

        apply_refresh_result(state, {:error, error})
      else
        stale_error = %Error{kind: :stale_epoch, phase: :capture, certainty: :no_write}
        reply_waiters(state, {:error, stale_error})
      end

    {:noreply, maybe_start_pending(state)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{obs_monitor: ref} = state
      ) do
    err = %Error{kind: :connection_lost, phase: :capture, details: %{reason: reason}}
    state = %{state | observation: nil, obs_monitor: nil, sub_id: nil}
    {:noreply, mark_status(state, :disconnected, err)}
  end

  def handle_info({Observation, obs, :available}, %{observation: obs} = state) do
    {:noreply, drain_observation(state, obs, 0, false)}
  end

  def handle_info(:fallback_poll, state) do
    state =
      if state.in_flight == nil do
        start_refresh(state, [])
      else
        state
      end

    {:noreply, schedule_fallback(state)}
  end

  def handle_info({:EXIT, owner, reason}, %{owner: owner} = state) when reason != :normal do
    {:stop, reason, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_reference(state.fallback_timer), do: Process.cancel_timer(state.fallback_timer)
    if is_reference(state.obs_monitor), do: Process.demonitor(state.obs_monitor, [:flush])

    state = cancel_in_flight(state)

    cond do
      state.owns_observation and is_pid(state.observation) ->
        try do
          Observation.stop(state.observation)
        catch
          :exit, _reason -> :ok
        end

      is_pid(state.observation) and is_reference(state.sub_id) ->
        try do
          Observation.unregister(state.observation, state.sub_id)
        catch
          :exit, _reason -> :ok
        end

      true ->
        :ok
    end

    :ok
  end

  defp cancel_in_flight(%{in_flight: nil} = state), do: state

  defp cancel_in_flight(%{in_flight: %{pid: pid, ref: ref}} = state) do
    Process.exit(pid, :kill)
    Process.demonitor(ref, [:flush])

    receive do
      {^ref, _result} -> :ok
    after
      0 -> :ok
    end

    %{state | in_flight: nil}
  end

  defp drain_observation(state, _obs, iter, dirty?) when iter >= @max_drain_batches do
    apply_dirty(state, dirty?)
  end

  defp drain_observation(state, obs, iter, dirty?) do
    read_opts = [
      epoch: state.obs_epoch,
      after: state.obs_cursor,
      limit: @drain_limit,
      timeout: 0
    ]

    case safe_obs_read(obs, state.sub_id, read_opts) do
      {:ok, batch} ->
        batch_dirty? =
          dirty? or
            batch.gap != nil or
            Enum.any?(batch.events, &MapSet.member?(@topo_notifications, &1.kind))

        state = %{state | obs_epoch: batch.epoch, obs_cursor: batch.cursor}

        cond do
          batch.status == :disconnected ->
            mark_status(state, :disconnected, state.status.last_error)

          length(batch.events) == @drain_limit ->
            drain_observation(state, obs, iter + 1, batch_dirty?)

          true ->
            apply_dirty(state, batch_dirty?)
        end

      {:error, %Error{kind: :stale_epoch}} ->
        case safe_obs_status(obs) do
          {:ok, %{epoch: new_epoch}} ->
            state = %{state | obs_epoch: new_epoch, obs_cursor: 0}
            drain_observation(state, obs, iter + 1, true)

          :error ->
            mark_status(state, :disconnected, state.status.last_error)
        end

      {:error, error} ->
        mark_status(state, :disconnected, error)
    end
  end

  defp apply_dirty(state, false), do: state

  defp apply_dirty(state, true) do
    next_state = if(state.snapshot == nil, do: :loading, else: :stale)
    state = mark_status(state, next_state, state.status.last_error)

    if state.in_flight == nil do
      start_refresh(state, [])
    else
      %{state | refresh_pending: true}
    end
  end

  defp safe_obs_read(obs, sub_id, opts) do
    try do
      Observation.read(obs, sub_id, opts)
    catch
      :exit, reason ->
        {:error, %Error{kind: :connection_lost, phase: :capture, details: %{reason: reason}}}
    end
  end

  defp safe_obs_status(obs) do
    try do
      {:ok, Observation.status(obs)}
    catch
      :exit, _reason -> :error
    end
  end

  defp initial_status(epoch, fallback_polling, exit_state) do
    %{
      state: :loading,
      epoch: epoch,
      server_instance: nil,
      updated_at: nil,
      last_error: nil,
      fallback_polling: fallback_polling,
      pane_exit_reporting: exit_state
    }
  end

  defp detect_fallback(_server, override, false) when override in [:qualified, :unverified],
    do: {override, false}

  defp detect_fallback(_server, _override, false), do: {:unknown, false}

  defp detect_fallback(_server, override, true) when override in [:qualified, :unverified] do
    {override, override != :qualified}
  end

  defp detect_fallback(server, nil, true) do
    case Server.capabilities(server, timeout: 1_500) do
      {:ok, %{pane_exit_reporting: %{state: :qualified}}} -> {:qualified, false}
      {:ok, %{pane_exit_reporting: %{state: :unverified}}} -> {:unverified, true}
      _ -> {:unknown, true}
    end
  end

  defp attach_observation(nil, nil, _server), do: {:ok, {nil, false, nil, nil, 0, 0}}

  defp attach_observation(obs_target, _session, _server) when not is_nil(obs_target) do
    case GenServer.whereis(obs_target) do
      nil ->
        {:error, %Error{kind: :not_found, phase: :connect, certainty: :no_write}}

      pid ->
        case safe_register(pid) do
          {:ok, sub_id, cursor} ->
            mon = Process.monitor(pid)
            {:ok, {pid, false, mon, sub_id, cursor.epoch, cursor.cursor}}

          {:error, error} ->
            {:error, error}
        end
    end
  end

  defp attach_observation(nil, session, server) do
    case Observation.start_link(server: server, session: session, output_panes: :none) do
      {:ok, obs} ->
        case safe_register(obs) do
          {:ok, sub_id, cursor} ->
            mon = Process.monitor(obs)
            {:ok, {obs, true, mon, sub_id, cursor.epoch, cursor.cursor}}

          {:error, error} ->
            try do
              Observation.stop(obs)
            catch
              :exit, _reason -> :ok
            end

            {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp safe_register(pid) do
    try do
      Observation.register(pid, notify: self())
    catch
      :exit, reason ->
        {:error, %Error{kind: :connection_lost, phase: :connect, details: %{reason: reason}}}
    end
  end

  defp start_refresh(state, options) do
    merged = merge_budgets(state.budgets, options)
    server = state.server
    query = state.query
    epoch = state.epoch

    task =
      Task.async(fn ->
        if query do
          Query.snapshot(query, server, merged)
        else
          Capture.fetch(server, merged)
        end
      end)

    %{state | in_flight: %{ref: task.ref, pid: task.pid, epoch: epoch}, refresh_pending: false}
  end

  defp merge_budgets(base, options) do
    base =
      cond do
        Keyword.has_key?(options, :timeout) -> Keyword.delete(base, :deadline)
        Keyword.has_key?(options, :deadline) -> Keyword.delete(base, :timeout)
        true -> base
      end

    Keyword.merge(base, options)
  end

  defp maybe_start_pending(%{refresh_pending: true, in_flight: nil} = state),
    do: start_refresh(state, [])

  defp maybe_start_pending(state), do: state

  defp apply_refresh_result(state, {:ok, %Snapshot{} = snap}) do
    status = %{
      state.status
      | state: :ready,
        epoch: state.epoch,
        server_instance: snap.server_instance,
        updated_at: System.monotonic_time(:millisecond),
        last_error: nil
    }

    state = %{state | snapshot: snap, status: status}
    publish(state)
    reply_waiters(state, {:ok, snap, status})
  end

  defp apply_refresh_result(state, {:error, %Error{} = error}) do
    next_state =
      cond do
        error.kind in [:connection_lost, :server_not_running, :transport_unavailable] ->
          :disconnected

        state.snapshot != nil ->
          :stale

        true ->
          :disconnected
      end

    status = %{state.status | state: next_state, epoch: state.epoch, last_error: error}
    state = %{state | status: status}
    publish(state)
    reply_waiters(state, {:error, error})
  end

  defp mark_status(state, new_state, last_error) do
    status = %{state.status | state: new_state, last_error: last_error}
    state = %{state | status: status}
    publish(state)
    state
  end

  defp publish(state) do
    :ets.insert(state.table, {:current, state.snapshot, state.status})
  end

  defp reply_waiters(state, reply) do
    Enum.each(state.waiters, &GenServer.reply(&1, reply))
    %{state | waiters: []}
  end

  defp schedule_fallback(state) do
    if is_reference(state.fallback_timer), do: Process.cancel_timer(state.fallback_timer)
    timer = Process.send_after(self(), :fallback_poll, state.fallback_poll_ms)
    %{state | fallback_timer: timer}
  end
end
