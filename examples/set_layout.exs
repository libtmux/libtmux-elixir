alias LibTmux.{Pane, Selection, Server, Snapshot, Window}

Server.with_owned(fn server ->
  command = [command: {:argv, ["/bin/cat"]}]
  Server.new_session!(server, "work", command)
  pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
  Pane.split!(server, pane, Keyword.put(command, :axis, :vertical))

  {:ok, window} =
    Snapshot.fetch(Server.snapshot!(server), :window, pane.window_id)

  :ok = Window.select_layout!(server, window, :even_horizontal)

  after_layout = Server.snapshot!(server)
  {:ok, window} = Snapshot.fetch(after_layout, :window, pane.window_id)
  [left, right] = after_layout |> Window.panes(window) |> Enum.to_list()
  true = left.height == window.height and right.height == window.height
  true = left.width + 1 + right.width == window.width
  true = abs(left.width - right.width) <= 1

  result = %{layout: "even-horizontal", panes: [left.id, right.id]}
  IO.puts(JSON.encode!(result))
end)
