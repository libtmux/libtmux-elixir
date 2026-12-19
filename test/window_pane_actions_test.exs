defmodule LibTmux.WindowPaneActionsTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Pane, Ref, Selection, Server, Session, Snapshot, Window}

  test "validates wait_for channels, layout presets, and rotate directions without I/O" do
    server = Server.new(executable: "/nonexistent/tmux", socket: "/nonexistent/sock")
    window = %Ref{entity: :window, id: "@0", server_instance: "inst"}

    assert {:error, %Error{kind: :invalid_command, path: [:channel]}} =
             Server.wait_for(server, "bad channel")

    assert {:error, %Error{kind: :invalid_command, path: [:options, :mode]}} =
             Server.wait_for(server, "ok", mode: :invalid)

    assert {:error, %Error{kind: :invalid_command, path: [:layout]}} =
             Window.select_layout(server, window, :bogus_preset)

    assert {:error, %Error{kind: :invalid_command, path: [:layout]}} =
             Window.select_layout(server, window, "bad\nlayout")

    assert {:error, %Error{kind: :invalid_command, path: [:options, :direction]}} =
             Window.rotate(server, window, direction: :sideways)

    assert_raise Error, fn -> Server.wait_for_command("bad channel") end
  end

  @tag :integration
  test "window and pane actions plus wait_for work end-to-end on an owned server" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{ref: session} = Server.new_session!(server, "actions", command: {:argv, ["/bin/cat"]})

      %{ref: win2} =
        Session.new_window!(server, session, "second", command: {:argv, ["/bin/cat"]})

      before = Server.snapshot!(server)
      win1 = before |> Snapshot.windows() |> Selection.one!(id: [not: win2.id])
      pane1 = before |> Window.panes(win1) |> Selection.one!()

      :ok = Window.select!(server, win2)
      selected = Server.snapshot!(server)

      assert selected
             |> Snapshot.window_links()
             |> Selection.one!(window_id: win2.id)
             |> Map.fetch!(:active)

      :ok = Window.swap!(server, win1, win2)
      swapped = Server.snapshot!(server)
      link1_after = swapped |> Snapshot.window_links() |> Selection.one!(window_id: win1.id)
      link2_after = swapped |> Snapshot.window_links() |> Selection.one!(window_id: win2.id)
      assert link1_after.index == 1
      assert link2_after.index == 0

      :ok = Window.move!(server, win2, session, 9)
      moved = Server.snapshot!(server)
      link9 = moved |> Snapshot.window_links() |> Selection.one!(index: 9)
      assert link9.window_id == win2.id

      %{ref: pane2} = Pane.split!(server, pane1, axis: :vertical, command: {:argv, ["/bin/cat"]})
      :ok = Window.select_layout!(server, win1, :even_horizontal)
      laid_out = Server.snapshot!(server)
      {:ok, win1_after} = Snapshot.fetch(laid_out, :window, win1.id)
      [left, right] = laid_out |> Window.panes(win1_after) |> Enum.to_list()
      assert left.height == win1_after.height and right.height == win1_after.height
      assert abs(left.width - right.width) <= 1

      :ok = Pane.select!(server, pane2)
      focused = Server.snapshot!(server)
      assert {:ok, %{active: true}} = Snapshot.fetch(focused, :pane, pane2.id)

      {:ok, pane1_pre} = Snapshot.fetch(focused, :pane, pane1.id)
      {:ok, pane2_pre} = Snapshot.fetch(focused, :pane, pane2.id)
      :ok = Pane.swap!(server, pane1, pane2)
      after_swap = Server.snapshot!(server)
      {:ok, pane1_swapped} = Snapshot.fetch(after_swap, :pane, pane1.id)
      {:ok, pane2_swapped} = Snapshot.fetch(after_swap, :pane, pane2.id)
      assert pane1_swapped.index == pane2_pre.index
      assert pane2_swapped.index == pane1_pre.index

      :ok = Window.rotate!(server, win1, direction: :up)
      after_rotate = Server.snapshot!(server)
      {:ok, pane1_rotated} = Snapshot.fetch(after_rotate, :pane, pane1.id)
      assert pane1_rotated.index == pane1_pre.index

      :ok = Pane.send_text!(server, pane1, String.duplicate("line\n", 40))

      assert {:ok, %{stdout: size_before}} =
               Server.run(
                 server,
                 LibTmux.Command.new("display-message", [
                   "-p",
                   "-t",
                   pane1.id,
                   ~S"#{history_size}"
                 ])
               )

      assert size_before |> String.trim() |> String.to_integer() > 0
      :ok = Pane.clear_history!(server, pane1)

      assert {:ok, %{stdout: "0\n"}} =
               Server.run(
                 server,
                 LibTmux.Command.new("display-message", [
                   "-p",
                   "-t",
                   pane1.id,
                   ~S"#{history_size}"
                 ])
               )

      {:ok, pane2_before_respawn} = Snapshot.fetch(after_rotate, :pane, pane2.id)
      :ok = Pane.respawn!(server, pane2, kill_running: true, command: {:argv, ["/bin/cat"]})
      after_respawn = Server.snapshot!(server)
      {:ok, pane2_after_respawn} = Snapshot.fetch(after_respawn, :pane, pane2.id)
      assert pane2_after_respawn.pid != pane2_before_respawn.pid

      wrong_ref = %Ref{entity: :window, id: win2.id, server_instance: "wrong-instance"}
      assert {:error, %Error{kind: :stale_target}} = Window.move(server, wrong_ref, session, 8)
      assert {:error, %Error{kind: :stale_target}} = Window.swap(server, wrong_ref, win1)
      wrong_pane = %Ref{entity: :pane, id: pane2.id, server_instance: "wrong-instance"}
      assert {:error, %Error{kind: :stale_target}} = Pane.swap(server, wrong_pane, pane1)

      :ok = LibTmux.wait_for!(server, "stage3-sig", mode: :signal)
      :ok = LibTmux.wait_for!(server, "stage3-sig", timeout: 1000)

      :ok = Server.wait_for!(server, "stage3-lock", mode: :lock)

      waiter =
        Task.async(fn -> Server.wait_for(server, "stage3-lock", mode: :lock, timeout: 2000) end)

      Process.sleep(50)
      :ok = Server.wait_for!(server, "stage3-lock", mode: :unlock)
      assert {:ok, %{value: :ok}} = Task.await(waiter)
    end)
  end
end
