alias LibTmux.{Ref, Selection, Server, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})
  snapshot = Server.snapshot!(server)
  window = snapshot |> Snapshot.windows() |> Selection.one!()
  {:ok, ref} = Ref.from_observation(window)

  :ok = Window.rename!(server, ref, "editor")

  {:ok, %Window{name: "editor"} = updated} =
    Snapshot.fetch(Server.snapshot!(server), :window, window.id)

  IO.puts(JSON.encode!(%{window: updated.id, name: updated.name}))
end)
