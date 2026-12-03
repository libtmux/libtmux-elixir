alias LibTmux.{Deadline, Error, Pane, Ref, Selection, Server, Snapshot}

defmodule InteractiveDemo do
  def await_line(server, pane, line, timeout) do
    capture_until(server, pane, line, Deadline.new(timeout), "")
  end

  defp capture_until(server, pane, line, deadline, last_screen) do
    case Deadline.remaining(deadline) do
      0 ->
        {:timeout, last_screen}

      remaining ->
        case Pane.capture(server, pane, timeout: remaining, max_bytes: 4096) do
          {:ok, %{value: screen}} ->
            remaining = Deadline.remaining(deadline)

            cond do
              remaining == 0 ->
                {:timeout, screen}

              line in String.split(screen, "\n") ->
                {:ok, line}

              true ->
                Process.sleep(min(25, remaining))
                capture_until(server, pane, line, deadline, screen)
            end

          {:error, %Error{kind: :timeout} = error} ->
            if error.details[:cleanup] == :unknown, do: raise(error)
            {:timeout, last_screen}

          {:error, error} ->
            raise error
        end
    end
  end
end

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

    case InteractiveDemo.await_line(server, pane, "READY", 5000) do
      {:ok, "READY"} ->
        :ok

      {:timeout, screen} ->
        raise "Notebook did not become ready. Last screen:\n#{screen}"
    end

    # docs:begin submit
    Pane.send_text!(server, pane, "buy milk")
    unless omit_enter?, do: Pane.send_keys!(server, pane, ["Enter"])

    InteractiveDemo.await_line(server, pane, "SAVED 1", timeout)
    # docs:end submit
  end)

case result do
  {:ok, receipt} ->
    IO.puts(receipt)

  {:timeout, screen} ->
    message = "Timed out after #{timeout} ms waiting for SAVED 1."
    IO.puts(:stderr, message <> " Last screen:")
    IO.puts(:stderr, String.trim_trailing(screen))
    System.halt(124)
end
