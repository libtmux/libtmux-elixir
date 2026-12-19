alias LibTmux.{Query, Server}

Server.with_owned(fn server ->
  Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})

  {:ok, panes, diag} =
    Query.panes()
    |> Query.select([:id, :active, :current_command])
    |> Query.where(active: true)
    |> Query.fetch_with_diagnostics(server)

  [pane] = Enum.to_list(panes)
  true = diag.commands == 1
  true = pane.width == :unloaded

  IO.puts(JSON.encode!(%{id: pane.id, commands: diag.commands}))
end)
