alias LibTmux.{Pane, Server, Session, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  %{id: session_id} =
    Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})

  snapshot = Server.snapshot!(server)
  {:ok, %Session{} = session} = Snapshot.fetch(snapshot, :session, session_id)
  windows = Snapshot.related(snapshot, :session, session_id, :windows)
  [%Window{} = window] = windows
  [%Pane{} = pane] = Snapshot.related(snapshot, :window, window.id, :panes)

  location = %{session: session.name, window: window.id, pane: pane.id}
  IO.puts(JSON.encode!(location))
end)
