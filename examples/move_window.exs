alias LibTmux.{Selection, Server, Snapshot, Window}

Server.with_owned(fn server ->
  %{ref: session} =
    Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})

  link =
    server |> Server.snapshot!() |> Snapshot.window_links() |> Selection.one!()

  :ok = Window.move!(server, link, session, 7)

  moved =
    server |> Server.snapshot!() |> Snapshot.window_links() |> Selection.one!()

  true = moved.id == {link.session_id, 7, link.window_id}
  true = moved.index != link.index

  IO.puts(JSON.encode!(%{window: moved.window_id, from: link.index, to: 7}))
end)
