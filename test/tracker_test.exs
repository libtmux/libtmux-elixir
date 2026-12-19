defmodule LibTmux.TrackerTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Observation, Query, Server, Session, Snapshot, Tracker}

  test "epoch fencing discards late refresh results and gates fallback polling" do
    server = Server.new(executable: "/nonexistent/tmux", socket: "/nonexistent/sock")

    {:ok, tracker} =
      Tracker.start_link(
        server: server,
        auto_refresh: false,
        pane_exit_reporting: :qualified
      )

    assert {:error, %Error{kind: :not_ready}} = Tracker.snapshot(tracker)
    assert %{state: :loading, epoch: 1, fallback_polling: false} = Tracker.status(tracker)

    table = Tracker.table(tracker)
    assert {:error, %Error{kind: :not_ready}} = Tracker.snapshot(table)
    assert %{state: :loading, epoch: 1, fallback_polling: false} = Tracker.status(table)

    {:ok, snap1} =
      Snapshot.new(%{session: [%{id: "$0", name: "first", attached_count: 0}]},
        server_instance: "linux:00000000-0000-0000-0000-000000000000:1:1",
        captured_from: 1,
        captured_until: 2,
        complete: [:session],
        fields: %{session: [:id, :name, :attached_count]}
      )

    {:ok, snap2} =
      Snapshot.new(%{session: [%{id: "$1", name: "second", attached_count: 0}]},
        server_instance: "linux:00000000-0000-0000-0000-000000000000:2:2",
        captured_from: 3,
        captured_until: 4,
        complete: [:session],
        fields: %{session: [:id, :name, :attached_count]}
      )

    assert :applied = Tracker.submit_refresh_result(tracker, 1, {:ok, snap1})
    assert {:ok, ^snap1, %{state: :ready, epoch: 1}} = Tracker.snapshot(tracker)

    assert 2 = Tracker.advance_epoch(tracker)
    assert {:ok, ^snap1, %{state: :stale, epoch: 2}} = Tracker.snapshot(tracker)

    # Late result from epoch 1 must be ignored.
    assert :stale_epoch = Tracker.submit_refresh_result(tracker, 1, {:ok, snap2})
    assert {:ok, ^snap1, %{state: :stale, epoch: 2}} = Tracker.snapshot(tracker)

    # Current epoch result succeeds.
    assert :applied = Tracker.submit_refresh_result(tracker, 2, {:ok, snap2})
    assert {:ok, ^snap2, %{state: :ready, epoch: 2}} = Tracker.snapshot(tracker)

    # Disconnect retains last known snapshot.
    err = %Error{kind: :connection_lost, phase: :capture}
    assert :applied = Tracker.submit_refresh_result(tracker, 2, {:error, err})
    assert {:ok, ^snap2, %{state: :disconnected, last_error: ^err}} = Tracker.snapshot(tracker)

    :ok = Tracker.stop(tracker)

    # Cached table handles stop cleanly without raising ArgumentError.
    assert {:error, %Error{kind: :not_ready}} = Tracker.snapshot(table)
    assert %{state: :disconnected} = Tracker.status(table)
  end

  test "respects override with auto_fallback_poll: false and fails on missing observation" do
    server = Server.new(executable: "/nonexistent/tmux", socket: "/nonexistent/sock")

    {:ok, tracker} =
      Tracker.start_link(
        server: server,
        auto_refresh: false,
        auto_fallback_poll: false,
        pane_exit_reporting: :qualified
      )

    assert %{pane_exit_reporting: :qualified, fallback_polling: false} = Tracker.status(tracker)
    :ok = Tracker.stop(tracker)

    assert {:error, %Error{kind: :not_found}} =
             Tracker.start_link(
               server: server,
               observation: :definitely_not_registered_tracker_obs,
               auto_refresh: false,
               auto_fallback_poll: false
             )
  end

  test "advance_epoch replies stale_epoch to in-flight refresh waiters" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "libtmux_tracker_slow_#{System.unique_integer([:positive])}.sh"
      )

    File.write!(tmp, "#!/bin/sh\nsleep 5\n")
    File.chmod!(tmp, 0o700)
    on_exit(fn -> File.rm(tmp) end)

    server = Server.new(executable: tmp, socket: "/nonexistent/sock")

    {:ok, tracker} =
      Tracker.start_link(
        server: server,
        auto_refresh: false,
        auto_fallback_poll: false,
        pane_exit_reporting: :qualified
      )

    waiter = Task.async(fn -> Tracker.refresh(tracker, timeout: 4_000) end)

    assert wait_until_fn(fn -> :sys.get_state(tracker).in_flight != nil end, 2_000)
    assert 2 = Tracker.advance_epoch(tracker)
    assert {:error, %Error{kind: :stale_epoch}} = Task.await(waiter, 2_000)
    assert :sys.get_state(tracker).in_flight == nil

    # A new refresh immediately after advance_epoch starts an epoch-2 task (not :stale_epoch).
    waiter2 = Task.async(fn -> Tracker.refresh(tracker, timeout: 4_000) end)
    assert wait_until_fn(fn -> match?(%{epoch: 2}, :sys.get_state(tracker).in_flight) end, 2_000)
    assert 3 = Tracker.advance_epoch(tracker)
    assert {:error, %Error{kind: :stale_epoch}} = Task.await(waiter2, 2_000)

    :ok = Tracker.stop(tracker)
  end

  defp wait_until_fn(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_fn(fun, deadline)
  end

  defp do_wait_fn(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
        after
          10 -> do_wait_fn(fun, deadline)
        end
    end
  end

  @tag :integration
  test "tracks live snapshots with zero-I/O reads and capability-gated fallback polling" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{id: sid, ref: sref} =
        Server.new_session!(server, "trk", command: {:argv, ["/bin/cat"]})

      {:ok, caps} = Server.capabilities(server)
      expected_fallback = caps.pane_exit_reporting.state != :qualified

      {:ok, tracker} =
        Tracker.start_link(
          server: server,
          session: sid,
          query: Query.sessions() |> Query.include([:window, :pane]),
          auto_refresh: false,
          fallback_poll_ms: 5_000
        )

      {:ok, snap, status} = Tracker.refresh(tracker)
      assert status.state == :ready
      assert status.fallback_polling == expected_fallback
      assert length(Enum.to_list(Snapshot.sessions(snap))) == 1

      # Create a window and verify the tracker reconciles via observation.
      Session.new_window!(server, sref, "trk-w2", command: {:argv, ["/bin/cat"]})
      {:ok, reconciled} = wait_for_windows(tracker, 2, 3_000)
      assert length(Enum.to_list(Snapshot.windows(reconciled))) == 2

      :ok = Tracker.stop(tracker)

      # Borrowed registered observation exiting propagates :disconnected.
      obs_name = :"tracker_obs_#{System.unique_integer([:positive])}"

      {:ok, obs} =
        Observation.start_link(server: server, session: sid, output_panes: :none, name: obs_name)

      {:ok, borrowed_tracker} =
        Tracker.start_link(
          server: server,
          observation: obs_name,
          auto_refresh: false,
          auto_fallback_poll: false,
          pane_exit_reporting: :qualified
        )

      {:ok, _, %{state: :ready}} = Tracker.refresh(borrowed_tracker)
      :ok = Observation.stop(obs)
      assert wait_until_status(borrowed_tracker, :disconnected, 2_000)
      :ok = Tracker.stop(borrowed_tracker)
    end)
  end

  defp wait_until_status(tracker, expected, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_status(tracker, expected, deadline)
  end

  defp do_wait_status(tracker, expected, deadline) do
    cond do
      Tracker.status(tracker).state == expected ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
        after
          20 -> do_wait_status(tracker, expected, deadline)
        end
    end
  end

  defp wait_for_windows(tracker, expected, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_windows(tracker, expected, deadline)
  end

  defp do_wait_windows(tracker, expected, deadline) do
    case Tracker.snapshot(tracker) do
      {:ok, snap, _status} ->
        if length(Enum.to_list(Snapshot.windows(snap))) >= expected do
          {:ok, snap}
        else
          retry_wait(tracker, expected, deadline)
        end

      _ ->
        retry_wait(tracker, expected, deadline)
    end
  end

  defp retry_wait(tracker, expected, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, :timeout}
    else
      receive do
      after
        25 -> do_wait_windows(tracker, expected, deadline)
      end
    end
  end
end
