alias LibTmux.{Ref, Server, Session, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  command = [command: {:argv, ["/bin/cat"]}]
  %{id: session_id} = Server.new_session!(server, "work", command)
  snapshot = Server.snapshot!(server)
  {:ok, session} = Snapshot.fetch(snapshot, :session, session_id)
  {:ok, ref} = Ref.from_observation(session)

  %{id: window_id} = Session.new_window!(server, ref, "logs", command)

  fresh = Server.snapshot!(server)
  windows = Snapshot.related(fresh, :session, session_id, :windows)
  window = Enum.find(windows, &(&1.id == window_id))
  %Window{name: "logs"} = window

  IO.puts(JSON.encode!(%{window: window.id, name: window.name}))
end)
