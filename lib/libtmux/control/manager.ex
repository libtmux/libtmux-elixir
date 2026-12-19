defmodule LibTmux.Control.Manager do
  @moduledoc false
  use GenServer, shutdown: 950

  alias LibTmux.{Deadline, Error}

  alias LibTmux.Control.{
    Admission,
    Births,
    EpochSupervisor,
    Guardian,
    Inbox,
    Lifetime,
    Records,
    Router,
    Waiters
  }

  alias LibTmux.Transport.Native.Driver
  @cleanup_ms 800

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @impl true
  def init(options) do
    options =
      Keyword.validate!(options, [
        :host,
        :view,
        :lifetime,
        :deadline,
        :payload,
        native_helper: nil,
        driver: {Driver, []},
        capacity: 32,
        metadata_capacity: 32,
        waiter_capacity: 32,
        retention_ms: 60_000
      ])

    lifetime = Keyword.fetch!(options, :lifetime)
    %{generation: generation, phase: phase} = Lifetime.status(lifetime)
    pool = Admission.new(options[:capacity])
    records = Records.new(pool)
    inbox = Inbox.new(options[:metadata_capacity], kinds: [:reconnect, :forget, :connection])
    waiters = Waiters.new(records, options[:waiter_capacity])
    payload = Keyword.fetch!(options, :payload)
    retention = options[:retention_ms]

    unless (match?({:target, data} when is_binary(data), payload) or
              (is_binary(payload) and byte_size(payload) <= 32_768)) and
             is_integer(retention) and retention in 1..600_000,
           do: raise(ArgumentError, "invalid bounded startup payload or retention")

    host = Keyword.fetch!(options, :host)

    unless is_pid(host) and node(host) == node(),
      do: raise(ArgumentError, "host must be a local PID")

    state = %{
      host: host,
      host_monitor: Process.monitor(host),
      view: Keyword.fetch!(options, :view),
      lifetime: lifetime,
      generation: generation,
      epoch: make_ref(),
      pool: pool,
      records: records,
      inbox: inbox,
      waiters: waiters,
      payload: payload,
      driver: options[:driver],
      native_helper: options[:native_helper],
      retention_ms: retention,
      phase: if(phase == :retired, do: :closed, else: :unknown),
      births: nil,
      pending: nil,
      qualification: nil,
      actors: %{epoch_supervisor: nil, router: nil, guardian: nil},
      monitors: %{},
      dead: MapSet.new(),
      deadline: Keyword.fetch!(options, :deadline),
      bootstrap: nil,
      instance: nil,
      native_retired: false,
      host_finalized: false,
      bound: false,
      router_stop_requested: false,
      unclean: phase != :retired,
      closing_at: nil,
      waiting: [],
      ready_waiting: [],
      retiring: [],
      metadata_fault: false,
      reason: nil,
      sweep_timer: nil
    }

    state = put_terminal(state, nil)

    state =
      if generation == 0 and phase == :retired do
        begin_start(state, state.deadline, true)
      else
        if phase != :retired, do: abandon(lifetime, generation)
        state
      end

    {:ok, state |> publish() |> schedule_sweep()}
  end

  @impl true
  def handle_info(:wake, state) do
    state = reap_inbox(harvest(state))
    state = requests(state)
    state = account(state) |> service_waiters() |> progress() |> publish() |> schedule_sweep()
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    state = reap_inbox(harvest(%{state | sweep_timer: nil}))
    state = requests(state)
    state = account(state) |> service_waiters() |> progress() |> publish() |> schedule_sweep()
    {:noreply, state}
  end

  def handle_info({Inbox, :wake, table, generation}, state) when table == state.inbox.table do
    Inbox.consume_wake(state.inbox, {self(), table, generation})

    state =
      state
      |> harvest()
      |> reap_inbox()
      |> requests()
      |> service_waiters()
      |> progress()
      |> publish()
      |> schedule_sweep()

    {:noreply, state}
  end

  def handle_info({Inbox, :wake, table, generation}, state)
      when table == state.waiters.inbox.table do
    Inbox.consume_wake(state.waiters.inbox, {self(), table, generation})
    {:noreply, state |> service_waiters() |> progress() |> publish() |> schedule_sweep()}
  end

  def handle_info({ref, result}, %{qualification: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = live_reconnects(%{state | qualification: nil})

    state =
      case result do
        {:ok, _payload} when state.waiting == [] -> state
        {:ok, payload} -> %{state | payload: payload}
        {:error, error} -> finish_list(state, :waiting, {:error, error})
      end

    {:noreply, state |> service_waiters() |> progress() |> publish() |> schedule_sweep()}
  end

  def handle_info(message, state) do
    state = service_waiters(state) |> guard_metadata() |> harvest()

    state =
      case state.pending do
        nil ->
          actor_event(state, message)

        pending ->
          case :gen_server.check_response(message, pending.id) do
            :no_reply -> actor_event(state, message)
            response -> supervisor_response(%{state | pending: nil}, pending.kind, response)
          end
      end

    {:noreply, state |> service_waiters() |> progress() |> publish() |> schedule_sweep()}
  end

  @impl true
  def terminate(_reason, state) do
    if is_reference(state.sweep_timer), do: Process.cancel_timer(state.sweep_timer)
    cancel_qualification(state)
    if state.births, do: Births.close(state.births)
    if state.phase != :closed, do: abandon(state.lifetime, state.generation)
    if state.pending, do: :gen_server.receive_response(state.pending.id, 0)
    :ok
  end

  defp begin_start(state, deadline, initial \\ false) do
    state = settle_retiring(state) |> service_waiters() |> guard_metadata()

    cond do
      state.metadata_fault or state.unclean ->
        poison(state)

      Lifetime.shutting_down?(state.lifetime) ->
        fail_waiters(state, :connection_closed)

      state.qualification ->
        state

      match?({:target, _}, state.payload) ->
        # A retired factory stays inert until a caller requests a new epoch.
        # Keep the epoch available for retry when no client has been opened.
        target = state.payload
        task = Task.async(fn -> LibTmux.Control.Start.payload(target, deadline) end)
        %{state | qualification: task}

      true ->
        reserve_epoch(state, deadline, initial)
    end
  end

  defp reserve_epoch(state, deadline, initial) do
    case Lifetime.begin_epoch(state.lifetime) do
      {:ok, generation} ->
        epoch = if initial, do: state.epoch, else: make_ref()
        births = Births.new(state.lifetime, generation, epoch, deadline)

        state = %{
          state
          | generation: generation,
            epoch: epoch,
            births: births,
            deadline: deadline,
            bootstrap: make_ref(),
            instance: nil,
            phase: :starting,
            native_retired: false,
            host_finalized: false,
            bound: false,
            router_stop_requested: false,
            unclean: false,
            closing_at: nil,
            reason: nil,
            actors: %{epoch_supervisor: nil, router: nil, guardian: nil},
            monitors: %{},
            dead: MapSet.new()
        }

        state = put_terminal(state, nil)

        if Lifetime.shutting_down?(state.lifetime),
          do: close(state, :connection_closed),
          else:
            request(state, :epoch, state.host, {:start_child, EpochSupervisor.child_spec(births)})

      {:error, %{kind: :connection_closed}} ->
        fail_waiters(state, :connection_closed)

      {:error, error} ->
        fail_waiters(%{state | phase: :unknown, unclean: true}, error.kind)
    end
  end

  defp request(%{pending: nil} = state, kind, target, payload) do
    id = :gen_server.send_request(target, payload)
    %{state | pending: %{id: id, kind: kind, target: target}}
  end

  defp supervisor_response(%{phase: :starting} = state, kind, {:reply, {:ok, pid}}) do
    role =
      case kind do
        :epoch -> :epoch_supervisor
        :router -> :router
        :guardian -> :guardian
      end

    if state.actors[role] == pid and Deadline.remaining(state.deadline) > 0 and
         Lifetime.status(state.lifetime) == %{generation: state.generation, phase: :starting} do
      common = [
        manager: self(),
        epoch: state.epoch,
        lifetime: state.lifetime,
        generation: state.generation,
        deadline: state.deadline,
        births: state.births,
        pool: state.pool,
        records: state.records.table,
        bootstrap: state.bootstrap,
        native_helper: state.native_helper
      ]

      case kind do
        :epoch ->
          options = Keyword.put(common, :waiter_inbox, state.waiters.inbox)

          request(
            state,
            :router,
            pid,
            {:start_child, Supervisor.child_spec({Router, options}, [])}
          )

        :router ->
          options =
            common ++
              [
                router: pid,
                payload: state.payload,
                driver: state.driver
              ]

          request(
            state,
            :guardian,
            state.actors.epoch_supervisor,
            {:start_child, Supervisor.child_spec({Guardian, options}, [])}
          )

        :guardian ->
          bind(state)
      end
    else
      close(state, :startup_closed)
    end
  end

  defp supervisor_response(state, :finalize, {:reply, reply})
       when reply in [:ok, {:error, :not_found}],
       do: %{state | host_finalized: true}

  defp supervisor_response(state, :finalize, _response), do: poison(state)

  defp supervisor_response(state, _kind, _response) when state.phase in [:closing, :unknown],
    do: state

  defp supervisor_response(state, _kind, _response), do: close(state, :startup_failed)

  defp harvest(%{births: nil} = state), do: state

  defp harvest(state) do
    case Births.snapshot(state.births) do
      {:ok, %{roles: roles}} ->
        Enum.reduce(roles, state, fn
          {_role, nil}, state ->
            state

          {role, pid}, state ->
            if state.actors[role] == pid do
              state
            else
              monitor = Process.monitor(pid)

              %{
                state
                | actors: Map.put(state.actors, role, pid),
                  monitors: Map.put(state.monitors, monitor, {role, pid})
              }
            end
        end)

      {:error, _error} ->
        poison(state)
    end
  end

  defp actor_event(state, {:router, epoch, router, {:ready, instance}})
       when epoch == state.epoch and router == state.actors.router and state.phase == :starting do
    if Deadline.remaining(state.deadline) > 0 and
         Lifetime.allows_write?(state.lifetime, state.generation) do
      state = publish(%{state | phase: :ready, instance: instance})

      if state.phase == :ready do
        state = Enum.reduce(state.waiting ++ state.ready_waiting, state, &connected(&2, &1))
        if state.metadata_fault, do: state, else: %{state | waiting: [], ready_waiting: []}
      else
        state
      end
    else
      close(state, :timeout)
    end
  end

  defp actor_event(state, {:guardian, epoch, guardian, {:draining, origin}})
       when epoch == state.epoch and guardian == state.actors.guardian and is_integer(origin) and
              state.phase in [:ready, :closing] do
    if origin <= System.monotonic_time(:millisecond) do
      expires_at = origin + @cleanup_ms
      %{state | closing_at: min(state.closing_at || expires_at, expires_at)}
    else
      close(state, :protocol_error)
    end
  end

  defp actor_event(state, {:guardian, epoch, guardian, {:retired, proof}})
       when epoch == state.epoch and guardian == state.actors.guardian do
    stderr = binary_part(proof.stderr, 0, min(byte_size(proof.stderr), 8192))

    state =
      put_terminal(state, %{
        reason: proof.reason.kind,
        phase: proof.reason.phase,
        stderr: :binary.copy(stderr)
      })

    state = close(state, :disconnected)

    if proof.cleanup == :retired and not is_nil(proof.proof),
      do: %{state | native_retired: true},
      else: poison(state)
  end

  defp actor_event(state, {:guardian, epoch, guardian, {:closing, error}})
       when epoch == state.epoch and guardian == state.actors.guardian,
       do: close(state, error.kind)

  defp actor_event(state, {:router, epoch, router, {:closing, error}})
       when epoch == state.epoch and router == state.actors.router, do: close(state, error.kind)

  defp actor_event(state, {:DOWN, monitor, :process, _pid, _reason})
       when monitor == state.host_monitor,
       do: state |> close(:host_down) |> poison()

  defp actor_event(state, {:DOWN, monitor, :process, pid, _reason}) do
    case Map.get(state.monitors, monitor) do
      {role, ^pid} ->
        state = %{
          state
          | dead: MapSet.put(state.dead, role),
            monitors: Map.delete(state.monitors, monitor)
        }

        if role == :router, do: Records.finalize(state.records, state.epoch, pid)
        state = if state.phase in [:starting, :ready], do: close(state, :actor_down), else: state
        if role == :guardian and not state.native_retired, do: poison(state), else: state

      _ ->
        state
    end
  end

  defp actor_event(state, _message), do: state

  defp close(%{phase: phase} = state, _kind) when phase in [:closing, :unknown], do: state
  defp close(%{phase: :closed} = state, _kind), do: state

  defp close(state, kind) do
    if state.births, do: Births.close(state.births)
    Lifetime.revoke(state.lifetime, state.generation)
    expires_at = System.monotonic_time(:millisecond) + @cleanup_ms

    state =
      %{
        state
        | phase: :closing,
          reason: kind,
          closing_at: min(state.closing_at || expires_at, expires_at)
      }
      |> harvest()

    state =
      if state.pending do
        pending = state.pending
        response = :gen_server.receive_response(pending.id, 0)
        state = %{state | pending: nil}

        case response do
          :timeout -> poison(state)
          response -> supervisor_response(state, pending.kind, response)
        end
      else
        state
      end

    fail_waiters(state, if(state.unclean, do: :cleanup_unknown, else: kind))
  end

  defp poison(state) do
    abandon(state.lifetime, state.generation)
    state = fail_waiters(%{state | unclean: true, phase: :unknown}, :cleanup_unknown)
    finish_list(state, :retiring, failure(:cleanup_unknown))
  end

  defp abandon(lifetime, 0), do: Lifetime.abandon_initial(lifetime)
  defp abandon(lifetime, generation), do: Lifetime.abandon(lifetime, generation)

  defp progress(%{phase: phase} = state) when phase in [:closing, :unknown] do
    state = harvest(state) |> stop_startup()
    children_gone = gone?(state, :router) and gone?(state, :guardian)

    cond do
      state.unclean and children_gone ->
        if state.actors.epoch_supervisor && not gone?(state, :epoch_supervisor),
          do: Process.exit(state.actors.epoch_supervisor, :kill)

        state

      state.pending == nil and children_gone and
        (state.native_retired or is_nil(state.actors.guardian)) and not state.host_finalized ->
        request(state, :finalize, state.host, {:terminate_child, :epoch})

      state.host_finalized and children_gone and gone?(state, :epoch_supervisor) ->
        if state.closing_at && state.closing_at <= System.monotonic_time(:millisecond) do
          poison(%{state | closing_at: nil})
        else
          case Lifetime.retired(state.lifetime, state.generation) do
            :ok ->
              if state.births, do: :ets.delete(state.births.table)
              %{state | phase: :closed, births: nil, closing_at: nil} |> settle_retiring()

            {:error, _error} ->
              poison(state)
          end
        end

      true ->
        state
    end
  end

  defp progress(%{phase: :closed} = state)
       when state.waiting != [] or not is_nil(state.qualification) do
    state = live_reconnects(state)

    cond do
      Lifetime.shutting_down?(state.lifetime) ->
        state |> fail_waiters(:connection_closed) |> cancel_qualification()

      state.waiting == [] ->
        cancel_qualification(state)

      true ->
        begin_start(state, %Deadline{expires_at: List.last(state.waiting).expires_at})
    end
  end

  defp progress(state), do: state

  defp cancel_qualification(%{qualification: nil} = state), do: state

  defp cancel_qualification(state) do
    Task.shutdown(state.qualification, :brutal_kill)
    %{state | qualification: nil}
  end

  defp live_reconnects(state) do
    {finished, active} =
      Enum.split_with(state.waiting, fn ticket ->
        Deadline.remaining(%Deadline{expires_at: ticket.expires_at}) == 0 or
          Inbox.closed?(state.inbox, ticket) != {:ok, false}
      end)

    Enum.reduce(finished, %{state | waiting: active}, &finish(&2, &1, failure(:timeout)))
  end

  defp gone?(state, role), do: is_nil(state.actors[role]) or MapSet.member?(state.dead, role)

  defp bind(%{bound: true} = state), do: state

  defp bind(state) do
    if is_pid(state.actors.router) and is_pid(state.actors.guardian) do
      send(state.actors.router, {:bind, self(), state.epoch, state.actors.guardian})
      %{state | bound: true}
    else
      state
    end
  end

  defp stop_startup(state) do
    state = bind(state)

    # The closed Births gate excludes a later Guardian and native startup.
    if is_nil(state.actors.guardian) and not gone?(state, :router) and
         not state.router_stop_requested do
      Process.exit(state.actors.router, :kill)
      %{state | router_stop_requested: true}
    else
      state
    end
  end

  defp account(state) do
    now = System.monotonic_time(:millisecond)

    state = observe_gate(state)

    state =
      if state.phase == :starting and Deadline.remaining(state.deadline) == 0,
        do: close(state, :timeout),
        else: state

    state =
      if state.closing_at && state.closing_at <= now do
        state = poison(state)

        for role <- [:router, :guardian, :epoch_supervisor],
            pid = state.actors[role],
            is_pid(pid) and not gone?(state, role),
            do: Process.exit(pid, :kill)

        %{state | closing_at: nil}
      else
        state
      end

    {:ok, entries} = Admission.entries(state.pool)

    destinations =
      Enum.uniq(
        for {_status, lease} <- entries,
            not Process.alive?(lease.destination),
            do: {lease.epoch, lease.destination}
      )

    Records.finalize(state.records, destinations)

    state =
      Enum.reduce(entries, state, fn {_status, lease}, state ->
        if lease.expires_at + state.retention_ms <= now do
          {waiters, _outcome} = Waiters.forget_current(state.waiters, lease)
          %{state | waiters: waiters}
        else
          state
        end
      end)

    expired_publication =
      Enum.any?(entries, fn {status, lease} ->
        status == :reserved and lease.epoch == state.epoch and lease.expires_at <= now
      end)

    state = if expired_publication, do: close(state, :timeout), else: state

    Enum.reduce([:waiting, :ready_waiting, :retiring], state, fn key, state ->
      {expired, active} = Enum.split_with(state[key], &(&1.expires_at <= now))
      state = Enum.reduce(expired, state, &finish(&2, &1, failure(:timeout)))
      if state.metadata_fault, do: state, else: Map.put(state, key, active)
    end)
  end

  defp requests(state) do
    state = service_waiters(state) |> guard_metadata() |> observe_gate()

    case if(state.metadata_fault, do: {:ok, []}, else: Inbox.take(state.inbox)) do
      {:ok, work} -> process_requests(state, work)
      {:error, _error} -> %{state | metadata_fault: true} |> guard_metadata()
    end
  end

  defp process_requests(state, work) do
    work =
      Enum.sort_by(work, fn
        {_ticket, {:connection, _action}} -> 0
        {_ticket, {:forget, _lease}} -> 1
        {_ticket, {:reconnect, nil}} -> 2
      end)

    Enum.reduce(work, state, fn
      {ticket, {:connection, :ready}}, state ->
        watch_ready(state, ticket)

      {ticket, {:connection, :retired}}, state ->
        watch_retired(state, ticket)

      {ticket, {:connection, :shutdown}}, state ->
        watch_shutdown(observe_gate(state), ticket)

      {ticket, {:reconnect, nil}}, state ->
        reconnect(state, ticket)

      {ticket, {:forget, lease}}, state ->
        {waiters, outcome} =
          if ticket.epoch == lease.epoch,
            do: Waiters.forget_current(state.waiters, lease),
            else: {state.waiters, failure(:stale_epoch)}

        finish(%{state | waiters: waiters}, ticket, outcome)
    end)
  end

  defp observe_gate(%{phase: phase} = state) when phase in [:starting, :ready] do
    observed = Lifetime.status(state.lifetime)
    allowed = if phase == :starting, do: [:starting, :ready], else: [:ready]

    if observed.generation == state.generation and observed.phase in allowed and
         not Lifetime.shutting_down?(state.lifetime),
       do: state,
       else: close(state, :closure_requested)
  end

  defp observe_gate(state), do: state

  defp reconnect(state, ticket) do
    cond do
      Lifetime.shutting_down?(state.lifetime) ->
        finish(state, ticket, failure(:connection_closed))

      state.unclean or state.metadata_fault ->
        finish(state, ticket, failure(:cleanup_unknown))

      ticket.epoch != state.epoch ->
        finish(state, ticket, failure(:stale_epoch))

      state.phase == :ready ->
        connected(state, ticket)

      state.phase == :starting ->
        %{state | waiting: [ticket | state.waiting]}

      state.phase == :closing ->
        %{state | waiting: [ticket | state.waiting]}

      state.phase == :closed ->
        begin_start(%{state | waiting: [ticket | state.waiting]}, %Deadline{
          expires_at: ticket.expires_at
        })
    end
  end

  defp fail_waiters(state, kind) do
    state |> finish_list(:waiting, failure(kind)) |> finish_list(:ready_waiting, failure(kind))
  end

  defp watch_ready(state, ticket) do
    cond do
      state.unclean or state.metadata_fault ->
        finish(state, ticket, failure(state.reason || :cleanup_unknown))

      ticket.epoch != state.epoch ->
        finish(state, ticket, failure(:stale_epoch))

      state.phase == :ready ->
        connected(state, ticket)

      state.phase == :starting ->
        %{state | ready_waiting: [ticket | state.ready_waiting]}

      true ->
        finish(state, ticket, failure(state.reason || :not_ready))
    end
  end

  defp watch_retired(state, ticket) do
    cond do
      state.unclean or state.metadata_fault -> finish(state, ticket, failure(:cleanup_unknown))
      ticket.epoch != state.epoch -> finish(state, ticket, failure(:stale_epoch))
      state.phase == :closed -> finish(state, ticket, :ok)
      state.phase == :closing -> %{state | retiring: [ticket | state.retiring]}
      true -> finish(state, ticket, failure(:not_closing))
    end
  end

  defp watch_shutdown(state, ticket) do
    cond do
      not Lifetime.shutting_down?(state.lifetime) -> finish(state, ticket, failure(:not_closing))
      state.unclean or state.metadata_fault -> finish(state, ticket, failure(:cleanup_unknown))
      state.phase == :closed -> finish(state, ticket, :ok)
      state.phase == :closing -> %{state | retiring: [ticket | state.retiring]}
      true -> finish(state, ticket, failure(:not_closing))
    end
  end

  defp settle_retiring(%{phase: :closed, unclean: false} = state),
    do: finish_list(state, :retiring, :ok)

  defp settle_retiring(state), do: state

  defp finish_list(state, key, outcome) do
    state = Enum.reduce(state[key], state, &finish(&2, &1, outcome))
    if state.metadata_fault, do: state, else: Map.put(state, key, [])
  end

  defp finish(state, ticket, outcome, options \\ []) do
    case Inbox.finish(state.inbox, ticket, outcome, options) do
      :ok ->
        state

      {:error, _error} ->
        abandon(state.lifetime, state.generation)
        %{state | metadata_fault: true}
    end
  end

  defp guard_metadata(%{metadata_fault: true, phase: phase} = state) when phase != :unknown,
    do: state |> close(:metadata_failed) |> poison()

  defp guard_metadata(%{metadata_fault: false} = state) do
    case Inbox.validate(state.inbox) do
      :ok -> state
      {:error, _error} -> %{state | metadata_fault: true} |> guard_metadata()
    end
  end

  defp guard_metadata(state), do: state

  defp service_waiters(state) do
    waiters = Waiters.turn(state.waiters)
    state = %{state | waiters: waiters}

    if waiters.fault && state.phase != :unknown,
      do: state |> close(:waiter_failed) |> poison(),
      else: state
  end

  defp connected(%{metadata_fault: fault, unclean: unclean} = state, ticket)
       when fault or unclean,
       do: finish(state, ticket, failure(:cleanup_unknown))

  defp connected(state, ticket) do
    finish(state, ticket, {:ok, endpoint(state)},
      references: [
        state.epoch,
        state.lifetime.word,
        state.pool.table,
        state.records.table,
        state.births.table,
        state.waiters.inbox.table,
        state.waiters.inbox.wake,
        state.waiters.inbox.receipts
      ]
    )
  end

  defp endpoint(state),
    do:
      Map.take(state, [
        :phase,
        :epoch,
        :generation,
        :lifetime,
        :pool,
        :records,
        :inbox,
        :instance,
        :births,
        :native_helper
      ])
      |> Map.merge(%{
        manager: self(),
        router: state.actors.router,
        waiter_inbox: state.waiters.inbox
      })

  defp put_terminal(state, diagnostic) do
    :ets.insert(state.view, {:terminal, state.epoch, state.generation, diagnostic})
    state
  end

  defp publish(state) do
    state = guard_metadata(state)
    :ets.insert(state.view, {:connection, endpoint(state)})
    state
  end

  defp reap_inbox(state) do
    case Inbox.reap(state.inbox) do
      {:ok, _count} -> state
      {:error, _error} -> %{state | metadata_fault: true}
    end
  end

  defp schedule_sweep(state) do
    if is_reference(state.sweep_timer), do: Process.cancel_timer(state.sweep_timer)

    timer =
      case next_sweep_delay(state) do
        nil -> nil
        delay -> Process.send_after(self(), :sweep, delay)
      end

    %{state | sweep_timer: timer}
  end

  defp next_sweep_delay(state) do
    {:ok, entries} = Admission.entries(state.pool)

    if idle?(state, entries) do
      nil
    else
      now = System.monotonic_time(:millisecond)

      deadlines =
        []
        |> maybe_add(state.phase == :starting, state.deadline.expires_at)
        |> maybe_add(is_integer(state.closing_at), state.closing_at)
        |> add_tickets(state.waiting)
        |> add_tickets(state.ready_waiting)
        |> add_tickets(state.retiring)

      deadlines =
        Enum.reduce(entries, deadlines, fn {status, lease}, acc ->
          acc =
            if status == :reserved and lease.epoch == state.epoch do
              [lease.expires_at | acc]
            else
              acc
            end

          ret_at = lease.expires_at + state.retention_ms
          if ret_at > now, do: [ret_at | acc], else: [now + 25 | acc]
        end)

      deadlines =
        Enum.reduce(state.waiters.active, deadlines, fn {_key, %{ticket: ticket}}, acc ->
          [ticket.expires_at | acc]
        end)

      case deadlines do
        [] -> 25
        list -> min(max(Enum.min(list) - now, 0), 25)
      end
    end
  end

  defp idle?(state, entries) do
    state.phase == :ready and
      is_nil(state.closing_at) and
      is_nil(state.qualification) and
      state.waiting == [] and
      state.ready_waiting == [] and
      state.retiring == [] and
      map_size(state.waiters.active) == 0 and
      entries == []
  end

  defp maybe_add(list, true, value) when is_integer(value), do: [value | list]
  defp maybe_add(list, _cond, _value), do: list

  defp add_tickets(list, tickets),
    do: Enum.reduce(tickets, list, fn ticket, acc -> [ticket.expires_at | acc] end)

  defp failure(kind), do: {:error, %Error{kind: kind, phase: :connect, certainty: :unknown}}
end
