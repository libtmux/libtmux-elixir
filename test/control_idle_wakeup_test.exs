defmodule LibTmux.ControlIdleWakeupTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Control, Deadline, Server}
  alias LibTmux.Control.Admission

  @tag :integration
  test "idle Control emits zero :sweep wakeups and still closes on request_close and reaps abandoned claims" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{id: sid} = Server.new_session!(server, "idle", command: {:argv, ["/bin/cat"]})

      {:ok, sweeps} =
        Control.with_connection(
          [server: server, session: {:existing, sid}, lane: :host_qualified],
          fn control ->
            assert {:ok, %{phase: :ready}} = Control.status(control)

            assert %{outcome: :completed} =
                     Control.execute!(control, Control.Request.field("pid"), timeout: 2_000)

            manager = control.endpoint.manager
            router = control.endpoint.router
            assert is_pid(manager)
            assert is_pid(router)

            :erlang.trace(manager, true, [:receive])
            :erlang.trace(router, true, [:receive])

            # Let any just-finished command bookkeeping settle before measuring idle window.
            receive do
            after
              80 -> :ok
            end

            flush_traces()

            deadline = System.monotonic_time(:millisecond) + 550
            count = collect_sweeps(manager, router, deadline, 0)

            :erlang.trace(manager, false, [:receive])
            :erlang.trace(router, false, [:receive])

            # Calling request_close on an idle connection wakes Manager promptly.
            assert :ok = Control.request_close(control)

            assert wait_until(
                     fn ->
                       match?(
                         {:ok, %{phase: p}} when p in [:closing, :closed],
                         Control.status(control)
                       )
                     end,
                     1_000
                   )

            count
          end
        )

      assert sweeps == 0, "expected 0 idle :sweep wakeups over 550 ms, got #{sweeps}"

      # An abandoned Admission.claim with an explicit :wake closes the idle epoch promptly.
      {:ok, :reaped} =
        Control.with_connection(
          [server: server, session: {:existing, sid}, lane: :host_qualified],
          fn control ->
            ep = control.endpoint
            {:ok, _lease} = Admission.claim(ep.pool, ep.epoch, ep.router, Deadline.new(60), 16)
            send(ep.manager, :wake)

            assert wait_until(
                     fn ->
                       match?(
                         {:ok, %{phase: p}} when p in [:closing, :closed],
                         Control.status(control)
                       )
                     end,
                     1_000
                   )

            :reaped
          end
        )
    end)
  end

  defp wait_until(fun, timeout_ms) do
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
          15 -> do_wait_until(fun, deadline)
        end
    end
  end

  defp flush_traces do
    receive do
      {:trace, _, :receive, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  defp collect_sweeps(manager, router, deadline, count) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:trace, pid, :receive, :sweep} when pid in [manager, router] ->
        collect_sweeps(manager, router, deadline, count + 1)

      {:trace, _, :receive, _} ->
        collect_sweeps(manager, router, deadline, count)
    after
      remaining -> count
    end
  end
end
