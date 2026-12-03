alias LibTmux.{Command, Ref, Selection, Server, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})
  snapshot = Server.snapshot!(server)
  window = snapshot |> Snapshot.windows() |> Selection.one!()
  {:ok, ref} = Ref.from_observation(window)
  :ok = Window.rename!(server, ref, "draft")

  # tmux remembers the signal even if the rename happens before the wait.
  hook = ["-w", "-t", window.id, "window-renamed", "wait-for -S renamed"]
  {:ok, _} = Server.run(server, Command.new("set-hook", hook))
  writer = Task.async(fn -> Window.rename!(server, ref, "ready") end)
  {:ok, _} = Server.run(server, Command.new("wait-for", ["renamed"]))
  :ok = Task.await(writer)

  {:ok, %Window{name: "ready"} = changed} =
    Snapshot.fetch(Server.snapshot!(server), :window, window.id)

  IO.puts(JSON.encode!(%{window: changed.id, name: changed.name}))
end)
