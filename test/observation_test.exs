defmodule LibTmux.ObservationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Observation, Pane, Ref, Selection, Server, Session, Snapshot, Window}

  test "ring buffer enforces event and byte bounds (including raw bytes) and reports gaps" do
    ring = Observation.ring_new(3, 100)

    ring =
      Enum.reduce(1..5, ring, fn i, acc ->
        Observation.ring_push(acc, 1, %{
          kind: :output,
          pane_id: "%0",
          data: "ev#{i}",
          raw: "ev#{i}"
        })
      end)

    assert ring.count == 3
    assert ring.oldest_seq == 3
    assert ring.dropped_events == 2

    {events, next, gap} = Observation.ring_read(ring, 0, 10)
    assert Enum.map(events, & &1.data) == ["ev3", "ev4", "ev5"]
    assert next == 5
    assert gap == %{dropped_events: 2, first_available: 3, requested_after: 0}

    # Un-decodable events with empty data still charge raw bytes against max_bytes.
    raw_ring = Observation.ring_new(10, 50)

    raw_ring =
      Observation.ring_push(raw_ring, 1, %{
        kind: :decode_error,
        pane_id: "%0",
        data: <<>>,
        raw: String.duplicate("x", 40)
      })

    assert raw_ring.bytes == 40

    raw_ring =
      Observation.ring_push(raw_ring, 1, %{
        kind: :decode_error,
        pane_id: "%0",
        data: <<>>,
        raw: String.duplicate("y", 40)
      })

    assert raw_ring.count == 1
    assert raw_ring.dropped_events == 1
  end

  test "decodes %output and %extended-output octal bytes and surfaces malformed payloads" do
    assert {:ok, %{kind: :output, pane_id: "%0", data: "hi\n"}} =
             Observation.decode_notification(:output, "%0 hi\\012", ["%0"])

    assert :skip = Observation.decode_notification(:output, "%1 hi", ["%0"])

    assert {:ok, %{kind: :extended_output, pane_id: "%2", data: "ok\r\n"}} =
             Observation.decode_notification(:extended_output, "%2 0 : ok\\015\\012", :all)

    assert :skip = Observation.decode_notification(:output, "%0 hi", :none)

    assert {:ok, %{kind: :decode_error, pane_id: "%0", data: <<>>}} =
             Observation.decode_notification(:output, "%0 \\999", ["%0"])

    assert {:ok, %{kind: :decode_error, pane_id: nil, data: <<>>}} =
             Observation.decode_notification(:output, "bad", :all)
  end

  @tag :integration
  test "streams pane output, reports gaps, rejects stale epoch/instance, and cleans up subscribers" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{id: sid, ref: sref} =
        Server.new_session!(server, "obs", command: {:argv, ["/bin/cat"]})

      pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()

      # Rejects stale server_instance on connect.
      stale_ref = %Ref{entity: :session, id: sid, server_instance: "wrong-instance"}

      assert {:error, %Error{kind: :stale_target}} =
               Observation.start_link(server: server, session: stale_ref)

      {:ok, obs} =
        Observation.start_link(
          server: server,
          session: sref,
          output_panes: [pane.id],
          max_events: 4,
          max_bytes: 4096
        )

      # Invalid options raise in caller without crashing Observation.
      assert_raise ArgumentError, fn -> Observation.register(obs, notify: :not_a_pid) end
      assert_raise ArgumentError, fn -> Observation.read(obs, make_ref(), timeout: -1) end
      assert Process.alive?(obs)

      {:ok, sub, c0} = Observation.register(obs, notify: self())
      assert c0.epoch == 1

      # Subscriber without notify: is still cleaned up on process exit.
      temp_task = Task.async(fn -> Observation.register(obs) end)
      {:ok, _temp_sub, _} = Task.await(temp_task)
      assert wait_until(fn -> Observation.status(obs).subscribers == 1 end)

      # Subscriber with owner: survives a short-lived registering worker's normal exit.
      me = self()
      owner_task = Task.async(fn -> Observation.register(obs, owner: me) end)
      owner_mon = Process.monitor(owner_task.pid)
      {:ok, owned_sub, _} = Task.await(owner_task)
      assert_receive {:DOWN, ^owner_mon, :process, _, :normal}, 1_000
      assert Observation.status(obs).subscribers == 2
      :ok = Observation.unregister(obs, owned_sub)
      assert Observation.status(obs).subscribers == 1

      # Emit output after registering and read with blocking wait.
      :ok = Pane.send_text!(server, pane, "OBS_BYTES_OK\n")
      assert_receive {Observation, ^obs, :available}, 2_000

      {:ok, batch} = collect_until(obs, sub, c0.epoch, c0.cursor, "OBS_BYTES_OK", 2_000)
      assert batch.epoch == 1
      assert Enum.any?(batch.events, &String.contains?(&1.data, "OBS_BYTES_OK"))

      # Topology notification on window rename.
      %{ref: wref} = Session.new_window!(server, sref, "w2", command: {:argv, ["/bin/cat"]})
      :ok = Window.rename!(server, wref, "renamed-obs")

      {:ok, topo} =
        Observation.read(obs, sub, epoch: c0.epoch, after: batch.cursor, timeout: 2_000)

      assert topo.epoch == 1
      assert topo.events != []

      # Overflow the 4-event ring buffer and confirm explicit gap report.
      for i <- 1..8 do
        :ok = Pane.send_text!(server, pane, "overflow-#{i}\n")
      end

      assert wait_until(fn -> Observation.status(obs).dropped_events >= 1 end)
      {:ok, after_gap} = Observation.read(obs, sub, epoch: c0.epoch, after: 0, timeout: 100)
      assert %{dropped_events: dropped} = after_gap.gap
      assert dropped > 0

      # Reconnect increments epoch and rejects reads from old epoch immediately.
      {:ok, c1} = Observation.reconnect(obs)
      assert c1.epoch == 2
      assert c1.cursor == 0

      assert {:error, %Error{kind: :stale_epoch}} =
               Observation.read(obs, sub, epoch: 1, after: 0, timeout: 5_000)

      status = Observation.status(obs)
      assert status.epoch == 2
      assert status.status in [:connecting, :connected]

      # Unregister cancels pending waiter cleanly.
      settled_cursor = drain_epoch(obs, sub, 2, 0)

      waiter =
        Task.async(fn ->
          Observation.read(obs, sub, epoch: 2, after: settled_cursor, timeout: 5_000)
        end)

      assert wait_until(fn -> :sys.get_state(obs).waiters != [] end)
      :ok = Observation.unregister(obs, sub)
      assert {:error, %Error{kind: :not_found}} = Task.await(waiter)

      # Supervisor :shutdown stops Observation cleanly and runs terminate/2.
      {:ok, sup} =
        Supervisor.start_link(
          [{Observation, server: server, session: sref, output_panes: :none}],
          strategy: :one_for_one
        )

      [{_, sup_obs, :worker, _}] = Supervisor.which_children(sup)
      sup_mon = Process.monitor(sup_obs)
      :ok = Supervisor.stop(sup, :normal)
      assert_receive {:DOWN, ^sup_mon, :process, ^sup_obs, :shutdown}, 2_000

      # Natural exit notifies subscriber and disconnects cleanly without 750ms stall.
      {:ok, sub2, _c2} = Observation.register(obs, notify: self())
      t0 = System.monotonic_time(:millisecond)
      :ok = Session.kill!(server, sref)
      assert_receive {Observation, ^obs, :available}, 2_000
      assert wait_until(fn -> Observation.status(obs).status == :disconnected end, 700)
      {:ok, disc} = Observation.read(obs, sub2, epoch: 2, after: 0, timeout: 200)
      assert disc.status == :disconnected
      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed < 700

      :ok = Observation.stop(obs)
    end)
  end

  defp drain_epoch(obs, sub, epoch, cursor) do
    case Observation.read(obs, sub, epoch: epoch, after: cursor, timeout: 150) do
      {:ok, %{events: [], cursor: next}} -> next
      {:ok, %{cursor: next}} -> drain_epoch(obs, sub, epoch, next)
    end
  end

  defp collect_until(obs, sub, epoch, after_seq, needle, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_collect(obs, sub, epoch, after_seq, needle, deadline, [])
  end

  defp do_collect(obs, sub, epoch, after_seq, needle, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    {:ok, batch} =
      Observation.read(obs, sub, epoch: epoch, after: after_seq, timeout: remaining)

    all = acc ++ batch.events

    if Enum.any?(all, &String.contains?(&1.data, needle)) or remaining == 0 do
      {:ok, %{batch | events: all}}
    else
      do_collect(obs, sub, epoch, batch.cursor, needle, deadline, all)
    end
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
        after
          20 -> do_wait_until(fun, deadline)
        end
    end
  end
end
