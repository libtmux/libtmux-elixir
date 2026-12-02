alias LibTmux.{Pane, Ref, Selection, Server, Session, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

receipt_program = ~S"""
stty -echo
printf 'READY\n'
IFS= read -r note || exit 1
printf 'SAVED 1\n'
exec /bin/cat
"""

Server.with_owned([executable: tmux], fn server ->
  {:ok, %{value: %{id: session_id}}} =
    Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})

  {:ok, snapshot} = Server.snapshot(server)
  session = snapshot |> Snapshot.sessions() |> Selection.one!(id: session_id)
  window = Session.active_window(snapshot, session)

  pane =
    snapshot
    |> Snapshot.panes()
    |> Selection.one!(window_id: window.id, active: true)

  {:ok, session_ref} = Ref.from_observation(session)
  {:ok, window_ref} = Ref.from_observation(window)
  {:ok, pane_ref} = Ref.from_observation(pane)

  Session.rename!(server, session_ref, "work")
  Window.rename!(server, window_ref, "editor", session: session_ref)
  :ok = Window.resize!(server, window_ref, width: 80, height: 28)

  %{id: created_id, ref: nil} =
    Pane.split!(server, pane_ref,
      axis: :horizontal,
      size: {:percent, 30},
      session: session_ref,
      command: {:argv, ["/bin/sh", "-c", receipt_program]}
    )

  :ok = Pane.resize!(server, pane_ref, width: 40, session: session_ref)
  {:ok, fresh} = Server.snapshot(server)
  {:ok, created_ref} = Snapshot.fetch_ref(fresh, :pane, created_id)
  Pane.wait_for_text!(server, created_ref, "READY", match: :line)
  :ok = Pane.send_text!(server, created_ref, "hello")
  :ok = Pane.send_keys!(server, created_ref, ["Enter"])
  receipt = "SAVED 1"

  screen =
    Pane.wait_for_text!(server, created_ref, receipt,
      match: :line,
      max_bytes: 4096
    )

  {:ok, %{name: "work"}} = Snapshot.fetch(fresh, :session, session.id)
  {:ok, resized} = Snapshot.fetch(fresh, :window, window.id)
  %{name: "editor", height: 28} = resized
  {:ok, %{width: 40}} = Snapshot.fetch(fresh, :pane, pane.id)
  before_split = Snapshot.fetch_ref(snapshot, :pane, created_id)
  {:error, %{kind: :not_found}} = before_split

  IO.puts(
    JSON.encode!(%{
      created_pane: created_id,
      captured_bytes: byte_size(screen),
      receipt: receipt
    })
  )
end)
