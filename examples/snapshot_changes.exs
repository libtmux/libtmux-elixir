alias LibTmux.{
  Pane,
  Ref,
  Selection,
  Server,
  Session,
  Snapshot,
  Window,
  WindowLink
}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  cat = [command: {:argv, ["/bin/cat"]}]
  %{id: source_id, ref: _} = Server.new_session!(server, "source", cat)

  %{id: destination_id, ref: destination_ref} =
    Server.new_session!(server, "destination", cat)

  setup = Server.snapshot!(server)
  source = setup |> Snapshot.sessions() |> Selection.one!(id: source_id)
  window = Session.active_window(setup, source)
  window_id = window.id
  pane = setup |> Window.panes(window) |> Selection.one!()
  {:ok, pane_ref} = Ref.from_observation(pane)
  Pane.split!(server, pane_ref, cat)

  for index <- [7, 8] do
    Window.link!(server, window, destination_ref, index)
  end

  before = Server.snapshot!(server)

  link7 =
    before
    |> Snapshot.window_links()
    |> Selection.one!(
      session_id: destination_id,
      index: 7
    )

  WindowLink.unlink!(server, link7)
  later = Server.snapshot!(server)

  # docs:begin memberships
  unless before.server_instance == later.server_instance do
    raise "the captures describe different tmux servers"
  end

  link_ids = fn snapshot ->
    :ok = Snapshot.require_complete!(snapshot, :window_link)
    Enum.map(Snapshot.window_links(snapshot), & &1.id)
  end

  before_ids = link_ids.(before)
  later_ids = link_ids.(later)
  removed = before_ids -- later_ids
  added = later_ids -- before_ids
  # docs:end memberships

  indexes = fn ids ->
    for {^destination_id, index, ^window_id} <- ids, do: index
  end

  {:ok, old_window} = Snapshot.fetch(before, :window, window_id)
  {:ok, window} = Snapshot.fetch(later, :window, window_id)
  old_panes = Enum.map(Window.panes(before, old_window), & &1.id)
  panes = Enum.map(Window.panes(later, window), & &1.id)

  IO.puts(
    JSON.encode!(%{
      removed: Enum.map(removed, &Tuple.to_list/1),
      added: Enum.map(added, &Tuple.to_list/1),
      destination_indexes: indexes.(later_ids),
      held_destination_indexes: indexes.(link_ids.(before)),
      window: window.id,
      panes: panes,
      same_panes: panes == old_panes
    })
  )
end)
