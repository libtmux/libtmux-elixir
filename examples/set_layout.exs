alias LibTmux.{Command, Pane, Ref, Selection, Server, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  command = [command: {:argv, ["/bin/cat"]}]
  Server.new_session!(server, "work", command)
  before = Server.snapshot!(server)
  pane = before |> Snapshot.panes() |> Selection.one!()
  {:ok, ref} = Ref.from_observation(pane)
  Pane.split!(server, ref, Keyword.put(command, :axis, :vertical))

  layout = "even-horizontal"
  args = ["-t", pane.window_id, layout]
  {:ok, _} = Server.run(server, Command.new("select-layout", args))

  after_layout = Server.snapshot!(server)
  {:ok, window} = Snapshot.fetch(after_layout, :window, pane.window_id)
  [left, right] = after_layout |> Window.panes(window) |> Enum.to_list()
  true = left.height == window.height and right.height == window.height
  true = left.width + 1 + right.width == window.width
  true = abs(left.width - right.width) <= 1

  IO.puts(JSON.encode!(%{layout: layout, panes: [left.id, right.id]}))
end)
