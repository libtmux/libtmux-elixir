alias LibTmux.{Error, Pane, Ref, Selection, Server, Snapshot}

omit_enter? =
  case System.argv() do
    [] -> false
    ["--omit-enter"] -> true
    _ -> raise ArgumentError, "expected no arguments or --omit-enter"
  end

notebook = ~S"""
set -e
stty -echo
printf 'READY\nType a note and press Enter.\n'

count=0
while IFS= read -r note; do
  printf '%s\n' "$note" >> "$TMUX_TMPDIR/notes"
  count=$((count + 1))
  printf 'SAVED %s\n' "$count"
done
"""

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
timeout = 650

result =
  Server.with_owned([executable: tmux], fn server ->
    script = Path.join(Path.dirname(server.socket), "notebook.sh")
    File.write!(script, notebook)
    command = {:argv, ["/bin/sh", script]}
    Server.new_session!(server, "notes", command: command)
    pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
    {:ok, pane} = Ref.from_observation(pane)

    Pane.wait_for_text!(server, pane, "READY", match: :line, max_bytes: 4096)

    # docs:begin submit
    Pane.send_text!(server, pane, "buy milk")
    unless omit_enter?, do: Pane.send_keys!(server, pane, ["Enter"])

    wait = [match: :line, max_bytes: 4096, timeout: timeout]
    Pane.wait_for_text(server, pane, "SAVED 1", wait)
    # docs:end submit
  end)

case result do
  {:ok, %{outcome: :completed}} ->
    IO.puts("SAVED 1")

  {:error, %Error{details: %{cleanup: :unknown}} = error} ->
    raise error

  {:error, %Error{kind: :timeout, details: details}} ->
    wait = Map.get(details, :text_wait, details)
    message = "Timed out after #{timeout} ms waiting for SAVED 1."
    IO.puts(:stderr, message <> " Last screen:")
    IO.puts(:stderr, String.trim_trailing(wait.last_screen || ""))
    System.halt(124)

  {:error, error} ->
    raise error
end
