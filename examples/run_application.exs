alias LibTmux.{Program, Ref, Selection, Server, Snapshot}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  Server.new_session!(server, "application", command: {:argv, ["/bin/cat"]})
  pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
  {:ok, target} = Ref.from_observation(pane)

  # docs:begin run
  {:ok, _report} = Program.capabilities(server, target)
  argv = ["/usr/bin/printf", "application complete\n"]

  {:ok, %{exit: {:status, 0}, screen: screen, pane_cleanup: :removed}} =
    Program.run(server, target, argv)

  true = String.contains?(screen, "application complete")
  IO.puts("exit=0 screen=application complete pane=removed")
  # docs:end run
end)
