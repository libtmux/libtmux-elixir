alias LibTmux.{Command, Selection, Server, Snapshot}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})
  before = Server.snapshot!(server)
  link = before |> Snapshot.window_links() |> Selection.one!()
  source = "#{link.session_id}:#{link.index}"
  destination = "#{link.session_id}:7"
  args = ["-s", source, "-t", destination]
  {:ok, _} = Server.run(server, Command.new("move-window", args))

  after_move = Server.snapshot!(server)
  moved = after_move |> Snapshot.window_links() |> Selection.one!()
  true = moved.id == {link.session_id, 7, link.window_id}
  true = moved.index != link.index

  IO.puts(JSON.encode!(%{window: moved.window_id, from: link.index, to: 7}))
end)
