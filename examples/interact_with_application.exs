alias LibTmux.{Program, Ref, Selection, Server, Snapshot}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  Server.new_session!(server, "input", command: {:argv, ["/bin/cat"]})
  pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
  {:ok, target} = Ref.from_observation(pane)

  # docs:begin input
  {:ok, _report} = Program.capabilities(server, target)
  {:ok, application} = Program.start(server, target, ["/usr/bin/wc", "-c"])

  :ok = Program.send_text(application, "pine")
  :ok = Program.send_keys(application, ["Enter", "C-d"])

  {:ok, %{exit: {:status, 0}, screen: screen}} =
    Program.await(application, 3_000)

  true = "5" in String.split(screen, "\n", trim: true)
  {:ok, %{pane_cleanup: :removed}} = Program.close(application, 3_000)
  IO.puts("exit=0 input_bytes=5 pane=removed")
  # docs:end input
end)
