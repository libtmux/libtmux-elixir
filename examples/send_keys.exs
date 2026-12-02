alias LibTmux.{Command, Pane, Ref, Selection, Server, Snapshot}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

program = ~S"""
stty -echo
"$1" -N -S "$2" wait-for -S ready
IFS= read -r note || exit 1
printf '%s\n' "$note" > "$3"
"$1" -N -S "$2" wait-for -S saved
exec /bin/cat
"""

Server.with_owned([executable: tmux], fn server ->
  receipt = Path.join(Path.dirname(server.socket), "receipt")
  argv = ["/bin/sh", "-c", program, "notes", tmux, server.socket, receipt]
  Server.new_session!(server, "notes", command: {:argv, argv})

  {:ok, _} = Server.run(server, Command.new("wait-for", ["ready"]))
  pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
  {:ok, ref} = Ref.from_observation(pane)

  :ok = Pane.send_text!(server, ref, "first note")
  :ok = Pane.send_keys!(server, ref, ["Enter"])

  {:ok, _} = Server.run(server, Command.new("wait-for", ["saved"]))
  "first note\n" = File.read!(receipt)
  IO.puts(JSON.encode!(%{received: "first note"}))
end)
