alias LibTmux.{Pane, Ref, Selection, Server, Session, Snapshot, Window}

receipt_program = ~S"""
stty -echo
printf 'READY\n'
IFS= read -r note || exit 1
printf 'SAVED 1\n'
exec /bin/cat
"""

Server.with_owned(fn server ->
  {:ok, %{value: %{id: session_id, ref: %Ref{} = session_ref}}} =
    Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})

  {:ok, snapshot} = Server.snapshot(server)
  session = snapshot |> Snapshot.sessions() |> Selection.one!(id: session_id)
  window = Session.active_window(snapshot, session)

  pane =
    snapshot
    |> Snapshot.panes()
    |> Selection.one!(window_id: window.id, active: true)

  Session.rename!(server, session, "work")
  Window.rename!(server, window, "editor", session: session_ref)
  :ok = Window.resize!(server, window, width: 80, height: 28)

  %{id: created_id, ref: %Ref{} = created_ref} =
    Pane.split!(server, pane,
      axis: :horizontal,
      size: {:percent, 30},
      session: session,
      command: {:argv, ["/bin/sh", "-c", receipt_program]}
    )

  :ok = Pane.resize!(server, pane, width: 40, session: session)
  Pane.wait_for_text!(server, created_ref, "READY", match: :line)
  :ok = Pane.send_text!(server, created_ref, "hello")
  :ok = Pane.send_keys!(server, created_ref, ["Enter"])
  receipt = "SAVED 1"

  screen =
    Pane.wait_for_text!(server, created_ref, receipt,
      match: :line,
      max_bytes: 4096
    )

  {:ok, fresh} = Server.snapshot(server)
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
