alias LibTmux.{Ref, Selection, Server, Session, Snapshot, Window, WindowLink}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  opts = [command: {:argv, ["/bin/cat"]}]
  %{id: north} = Server.new_session!(server, "north", opts)
  %{id: south} = Server.new_session!(server, "south", opts)
  initial = Server.snapshot!(server)

  window = Session.active_window(initial, initial.sessions[north])
  {:ok, source} = Ref.from_observation(window)
  {:ok, destination} = Ref.from_observation(initial.sessions[south])

  :ok = Window.link!(server, source, destination, 7)
  :ok = Window.link!(server, source, destination, 8)
  shared = Server.snapshot!(server)

  {:ok, link} = Snapshot.fetch(shared, :window_link, {south, 7, window.id})
  {:ok, membership} = Ref.from_observation(link)
  :ok = WindowLink.unlink!(server, membership)

  remaining =
    server
    |> Server.snapshot!()
    |> Snapshot.window_links()
    |> Selection.where(session_id: south, window_id: window.id)
    |> Enum.map(& &1.index)

  [8] = remaining
  IO.puts(JSON.encode!(%{shared_indexes: remaining}))
end)
