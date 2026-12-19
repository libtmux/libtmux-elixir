alias LibTmux.{Observation, Pane, Selection, Server, Snapshot}

Server.with_owned(fn server ->
  %{id: sid} =
    Server.new_session!(server, "obs", command: {:argv, ["/bin/cat"]})

  pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()

  opts = [server: server, session: sid, output_panes: [pane.id]]
  {:ok, obs} = Observation.start_link(opts)
  {:ok, sub, cur} = Observation.register(obs)
  :ok = Pane.send_text!(server, pane, "hi\n")

  read_opts = [epoch: cur.epoch, after: cur.cursor, timeout: 2_000]
  {:ok, batch} = Observation.read(obs, sub, read_opts)

  :ok = Observation.stop(obs)
  IO.puts(JSON.encode!(%{epoch: batch.epoch, count: length(batch.events)}))
end)
