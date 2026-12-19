alias LibTmux.{Server, Snapshot, Tracker}

Server.with_owned(fn server ->
  Server.new_session!(server, "live", command: {:argv, ["/bin/cat"]})
  {:ok, tracker} = Tracker.start_link(server: server, auto_refresh: false)
  {:ok, snap, status} = Tracker.refresh(tracker)

  count = snap |> Snapshot.sessions() |> Enum.count()
  IO.puts(JSON.encode!(%{state: status.state, sessions: count}))
  :ok = Tracker.stop(tracker)
end)
