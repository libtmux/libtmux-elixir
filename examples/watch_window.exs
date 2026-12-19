alias LibTmux.{Hook, Selection, Server, Snapshot, Window}

Server.with_owned(fn server ->
  Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})

  window =
    server |> Server.snapshot!() |> Snapshot.windows() |> Selection.one!()

  :ok = Window.rename!(server, window, "draft")

  # tmux remembers the signal even if the rename happens before the wait.
  signal = Server.wait_for_command("renamed", :signal)
  Hook.set!(server, window, "window-renamed", signal)
  writer = Task.async(fn -> Window.rename!(server, window, "ready") end)
  :ok = Server.wait_for!(server, "renamed")
  :ok = Task.await(writer)

  {:ok, %Window{name: "ready"} = changed} =
    Snapshot.fetch(Server.snapshot!(server), :window, window.id)

  IO.puts(JSON.encode!(%{window: changed.id, name: changed.name}))
end)
