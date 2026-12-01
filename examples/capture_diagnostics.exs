alias LibTmux.{Command, Error, Server}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  {:ok, _} = Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})
  {:ok, _} = Server.run(server, Command.new("split-window", ["-d", "/bin/cat"]))

  title = String.duplicate("demo", 250)
  panes = Server.snapshot!(server).panes

  for id <- Map.keys(panes) do
    args = ["-t", id, "-T", title]
    {:ok, _} = Server.run(server, Command.new("select-pane", args))
  end

  # docs:begin ceilings
  {:ok, narrow, narrow_report} =
    Server.snapshot_with_diagnostics(server, max_response_bytes: 1600)

  {:ok, wide, wide_report} =
    Server.snapshot_with_diagnostics(server, max_response_bytes: 4096)

  # docs:end ceilings

  assert_titles = fn snapshot ->
    true = map_size(snapshot.panes) == 2
    true = Enum.all?(snapshot.panes, fn {_id, pane} -> pane.title == title end)
  end

  assert_titles.(narrow)
  assert_titles.(wide)

  [%{bulk_command: cutoff}] = narrow_report.fallbacks

  {:error, %Error{kind: :resource_limit}, stopped_report} =
    Server.snapshot_with_diagnostics(server,
      max_response_bytes: 1600,
      max_commands: cutoff
    )

  reports = %{narrow: narrow_report, wide: wide_report, stopped: stopped_report}
  IO.puts(JSON.encode!(reports))
end)
