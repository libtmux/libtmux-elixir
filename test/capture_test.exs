defmodule LibTmux.CaptureTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Command, Error, Format, Ref, Schema, Selection, Server, Session, Snapshot}
  alias LibTmux.Test.{OwnedTmux, Processes, TmuxPath}

  @moduletag :integration
  @moduletag reason:
               "Captures linked topology and qualifies bounded reconciliation on an owned tmux server"

  @tag :capture_identity
  test "identity observations leave display hooks alone and preserve listing hooks" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = server(info)

    try do
      for {event, option} <- [
            {"after-display-message", "@identity_witness"},
            {"after-list-windows", "@listing_witness"}
          ] do
        assert {"", 0} =
                 OwnedTmux.command(fixture, [
                   "set-hook",
                   "-g",
                   event,
                   "set-option -s #{option} fired"
                 ])
      end

      assert {:ok, %Snapshot{server_instance: instance}} =
               Server.snapshot(server, max_commands: 13)

      assert {:ok, ^instance} = LibTmux.ProcessIdentity.read(info.server_pid)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@identity_witness"])

      assert {"fired\n", 0} =
               OwnedTmux.command(fixture, ["show-options", "-sqv", "@listing_witness"])
    after
      watch = OwnedTmux.watch_processes([info.server_pid, info.helper_pid, info.pane_pid])
      assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
      assert :ok = OwnedTmux.await_exit(watch)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  for pane_kind <- [:empty, :dead] do
    @tag pane_kind: pane_kind
    @tag :pid_capture
    test "capture preserves reported PID for #{pane_kind} panes", %{pane_kind: pane_kind} do
      fixture = start_supervised!({OwnedTmux, []})
      info = OwnedTmux.info(fixture)
      server = server(info)
      command = if pane_kind == :empty, do: [""], else: ["/bin/cat", "--"]

      assert {text, 0} =
               OwnedTmux.command(fixture, [
                 "split-window",
                 "-d",
                 "-P",
                 "-F",
                 ~S"#{pane_id}" | command
               ])

      pane_id = String.trim(text)

      try do
        if pane_kind == :dead do
          assert {_, 0} =
                   OwnedTmux.command(fixture, [
                     "set-option",
                     "-p",
                     "-t",
                     pane_id,
                     "remain-on-exit",
                     "on"
                   ])

          assert {_, 0} =
                   OwnedTmux.command(fixture, [
                     "set-hook",
                     "-p",
                     "-t",
                     pane_id,
                     "pane-died",
                     "wait-for -S capture-pid-dead"
                   ])

          assert {pid_text, 0} =
                   OwnedTmux.command(fixture, [
                     "display-message",
                     "-p",
                     "-t",
                     pane_id,
                     ~S"#{pane_pid}"
                   ])

          watch = OwnedTmux.watch_processes([pid_text |> String.trim() |> String.to_integer()])
          assert {_, 0} = OwnedTmux.command(fixture, ["send-keys", "-t", pane_id, "C-d"])
          assert {_, 0} = OwnedTmux.command(fixture, ["wait-for", "capture-pid-dead"])
          assert :ok = OwnedTmux.await_exit(watch)
        end

        assert {pid_text, 0} =
                 OwnedTmux.command(fixture, [
                   "display-message",
                   "-p",
                   "-t",
                   pane_id,
                   ~S"#{pane_pid}"
                 ])

        expected_pid =
          case String.trim(pid_text) do
            "" -> nil
            reported_pid -> String.to_integer(reported_pid)
          end

        assert {:ok, snapshot} = Server.snapshot(server)
        assert snapshot.panes[pane_id].pid === expected_pid

        if pane_kind == :dead do
          assert snapshot.panes[pane_id].dead

          assert {reported, 0} =
                   OwnedTmux.command(fixture, [
                     "display-message",
                     "-p",
                     "-t",
                     pane_id,
                     ~S"#{pane_dead_status}|#{pane_dead_signal}"
                   ])

          [status, signal] = reported |> String.trim() |> String.split("|", trim: false)

          expected_status =
            if status == "" do
              assert signal != ""
              nil
            else
              String.to_integer(status)
            end

          assert snapshot.panes[pane_id].exit_status === expected_status
        end

        assert [pane_id] ==
                 snapshot
                 |> Snapshot.panes()
                 |> Selection.where(pid: expected_pid)
                 |> Enum.map(& &1.id)

        positive =
          if is_integer(expected_pid) and expected_pid > 0, do: ["%0", pane_id], else: ["%0"]

        assert positive ==
                 snapshot
                 |> Snapshot.panes()
                 |> Selection.where(pid: [gt: 0])
                 |> Enum.map(& &1.id)
      after
        assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", pane_id])
        watch = OwnedTmux.watch_exit(info)
        assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
        assert :ok = OwnedTmux.await_exit(watch)
      end
    end
  end

  test "capture covers a live daemon before its first session and after its last" do
    {server, daemon} =
      Server.with_owned([executable: TmuxPath.executable()], fn server ->
        daemon = process(server, ~S"#{pid}")
        assert_empty_capture(server, daemon)

        %{id: id} = Server.new_session!(server, "occupied", command: {:argv, ["/bin/cat"]})
        pane = process(server, ~S"#{pane_pid}")
        assert {:ok, snapshot} = Server.snapshot(server, max_commands: 13)
        assert snapshot.server_instance == elem(daemon, 1)
        assert [%Session{id: ^id} = session] = Enum.to_list(Snapshot.sessions(snapshot))
        assert {:ok, ref} = Ref.from_observation(session)
        assert :ok = Session.kill!(server, ref)
        assert :ok = Processes.await_exit([pane])

        assert_empty_capture(server, daemon)

        assert {:error, %Error{kind: :resource_limit, details: %{reason: :commands}}} =
                 Server.snapshot(server, max_commands: 3)

        {server, daemon}
      end)

    assert :ok = Processes.await_exit([daemon])
    refute File.exists?(Path.dirname(server.socket))

    assert {:error, %Error{kind: :command_error, phase: :command, details: %{code: :other}}} =
             Server.snapshot(server)
  end

  test "capture retries when another client creates a session after the empty listing" do
    {server, processes} =
      Server.with_owned([executable: TmuxPath.executable()], fn server ->
        daemon = process(server, ~S"#{pid}")

        # Pause the first listing after ls, and let its trailing -F reach a filtered listing.
        alias_option = "command-alias[100]"

        command_alias =
          "list-sessions=ls; set-option -su #{alias_option}; " <>
            "wait-for -S listed; wait-for created; ls -f 0"

        assert {:ok, _} = run(server, "set-option", ["-s", alias_option, command_alias])

        capture = Task.async(fn -> Server.snapshot(server) end)
        assert {:ok, _} = run(server, "wait-for", ["listed"])
        %{id: id} = Server.new_session!(server, "arriving", command: {:argv, ["/bin/cat"]})
        pane = process(server, ~S"#{pane_pid}")
        assert {:ok, _} = run(server, "wait-for", ["-S", "created"])

        assert {:ok, snapshot} = Task.await(capture)
        assert snapshot.server_instance == elem(daemon, 1)
        assert [%Session{id: ^id}] = Enum.to_list(Snapshot.sessions(snapshot))

        {server, [daemon, pane]}
      end)

    assert :ok = Processes.await_exit(processes)
    refute File.exists?(Path.dirname(server.socket))
  end

  defp assert_empty_capture(server, {_pid, instance}) do
    assert {:ok, %Snapshot{server_instance: ^instance} = reported, %{commands: 4, fallbacks: []}} =
             Server.snapshot_with_diagnostics(server, max_commands: 4)

    assert map_size(reported.sessions) == 0

    assert {:ok, %Snapshot{server_instance: ^instance} = snapshot} =
             Server.snapshot(server, max_commands: 4)

    for entity <- Schema.entities() do
      assert %{complete: true, ids: ids, fields: fields} = snapshot.coverage.entities[entity]
      assert MapSet.size(ids) == 0
      assert fields == Map.new(Schema.fields(entity), fn {field, _} -> {field, :loaded} end)
      assert Selection.size(Selection.new(snapshot, entity)) == 0
    end
  end

  defp process(server, format) do
    assert {:ok, %{stdout: pid}} = run(server, "display-message", ["-p", format])
    pid |> String.trim() |> String.to_integer() |> Processes.identity!()
  end

  defp run(server, name, arguments), do: Server.run(server, Command.new(name, arguments))

  test "capture batches text fields while counting every tmux command" do
    fixture = start_supervised!({OwnedTmux, []})
    server = fixture |> OwnedTmux.info() |> server()
    assert {_, 0} = OwnedTmux.command(fixture, ["new-window", "-d", "/bin/cat", "--"])
    assert {:ok, snapshot} = Server.snapshot(server, max_commands: 13)
    assert map_size(snapshot.panes) == 2

    assert {:error, %Error{kind: :resource_limit, details: %{reason: :commands}}} =
             Server.snapshot(server, max_commands: 12)

    assert {:ok, %{server_exited: true, pane_exited: true}} =
             OwnedTmux.close(fixture)
  end

  test "response ceilings select different paths on the same 200-pane graph" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    script = Path.join(Path.dirname(info.socket), "panes.conf")

    for window <- 0..9 do
      if window > 0 do
        assert {_, 0} = OwnedTmux.command(fixture, ["new-window", "-d", "/bin/cat", "--"])
      end

      target = "@#{window}"
      assert {_, 0} = OwnedTmux.command(fixture, ["resize-window", "-t", target, "-y", "200"])
      split = Command.new("split-window", ["-d", "-t", target, "-l", "1", "/bin/cat", "--"])
      File.write!(script, List.duplicate(Command.render(split) <> "\n", 19))
      assert {_, 0} = OwnedTmux.command(fixture, ["source-file", script])
    end

    assert {pid_text, 0} = OwnedTmux.command(fixture, ["list-panes", "-a", "-F", ~S"#{pane_pid}"])
    pids = pid_text |> String.split() |> Enum.map(&String.to_integer/1)
    assert length(pids) == 200

    try do
      descriptor = server(info)
      assert {:ok, snapshot} = Server.snapshot(descriptor, max_commands: 13)
      assert map_size(snapshot.sessions) == 1
      assert map_size(snapshot.windows) == 10
      assert map_size(snapshot.panes) == 200

      # The combined title response exceeds 64 KiB; each physical row still fits.
      title = String.duplicate("large", 2400)

      for pane <- 0..5 do
        assert {_, 0} =
                 OwnedTmux.command(fixture, ["select-pane", "-t", "%#{pane}", "-T", title])
      end

      changed_ids = MapSet.new(0..5, &"%#{&1}")

      expected_titles =
        Map.new(snapshot.panes, fn {id, pane} ->
          {id, if(id in changed_ids, do: title, else: pane.title)}
        end)

      assert {:ok, large} = Server.snapshot(descriptor)
      assert map_size(large.panes) == 200
      assert Enum.all?(0..5, &(large.panes["%#{&1}"].title == title))

      assert {:ok, narrow, narrow_report} = Server.snapshot_with_diagnostics(descriptor)

      assert {:ok, wide, %{commands: 13, fallbacks: []}} =
               Server.snapshot_with_diagnostics(descriptor, max_response_bytes: 131_072)

      assert Map.new(narrow.panes, fn {id, pane} -> {id, pane.title} end) == expected_titles
      timestamps = [:id, :captured_from, :captured_until]
      assert Map.drop(narrow, timestamps) == Map.drop(wide, timestamps)

      assert %{
               commands: 15,
               fallbacks: [
                 %{
                   attempt: 1,
                   entity: :pane,
                   fields: [:current_command, :current_path, :title],
                   response_limit: 65_536,
                   bulk_command: cutoff,
                   bulk_bytes: 65_536,
                   batch_commands: 2,
                   individual_commands: 0
                 }
               ]
             } = narrow_report

      assert {:error, %Error{kind: :resource_limit, details: %{reason: :commands}}, stopped} =
               Server.snapshot_with_diagnostics(descriptor, max_commands: cutoff)

      assert %{
               commands: ^cutoff,
               fallbacks: [%{batch_commands: 0, batch_bytes: 0, individual_commands: 0}]
             } = stopped

      assert {:error, %Error{kind: :resource_limit}} =
               Server.snapshot(descriptor, max_bytes: 90_000)
    after
      watch = OwnedTmux.watch_processes([info.server_pid, info.helper_pid | pids])

      assert {:ok, %{server_exited: true, pane_exited: true}} =
               OwnedTmux.close(fixture)

      :ok = OwnedTmux.await_exit(watch)
      refute File.exists?(info.socket)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  test "oversized linked pane batches split and preserve each title" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)

    for _ <- 1..5 do
      assert {_, 0} =
               OwnedTmux.command(fixture, ["split-window", "-d", "-l", "2", "/bin/cat", "--"])
    end

    assert {_, 0} = OwnedTmux.command(fixture, ["link-window", "-s", "@0", "-t", "$0:5"])
    title_suffix = String.duplicate("long", 190) <> ~S( λ #{pid} "$HOME" \ )

    for index <- 0..5 do
      id = "%#{index}"
      title = Format.literal("pane #{id} " <> title_suffix)
      assert {_, 0} = OwnedTmux.command(fixture, ["select-pane", "-t", id, "-T", title])
    end

    assert {pid_text, 0} = OwnedTmux.command(fixture, ["list-panes", "-a", "-F", ~S"#{pane_pid}"])
    pids = pid_text |> String.split() |> Enum.map(&String.to_integer/1) |> Enum.uniq()

    try do
      server = server(info)
      assert {:ok, wide} = Server.snapshot(server)

      assert {:ok, snapshot, report} =
               Server.snapshot_with_diagnostics(server, max_response_bytes: 3072)

      assert %{fallbacks: [%{entity: :pane, batch_commands: 4, individual_commands: reads}]} =
               report

      assert reads >= 2
      assert report.commands == 13 + 4 + reads
      assert map_size(snapshot.window_links) == 2
      assert snapshot.panes == wide.panes
    after
      watch = OwnedTmux.watch_processes([info.server_pid, info.helper_pid | pids])
      assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
      assert :ok = OwnedTmux.await_exit(watch)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  test "large fields stay bounded by the complete encoded response" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    name = String.duplicate("x", 32_000)
    script = Path.join(Path.dirname(info.socket), "large-name.conf")
    command = Command.new("rename-window", ["-t", "@0", name])
    File.write!(script, Command.render(command, max_bytes: 131_072) <> "\n")
    assert {_, 0} = OwnedTmux.command(fixture, ["source-file", script])
    server = server(info)
    assert {:ok, snapshot} = Server.snapshot(server)
    assert snapshot.windows["@0"].name == name

    assert {:error, %Error{kind: :resource_limit}} =
             Server.snapshot(server, max_response_bytes: 32_010)

    assert {:error, %Error{kind: :resource_limit}, report} =
             Server.snapshot_with_diagnostics(server, max_response_bytes: 32_010)

    assert %{commands: commands, bytes: bytes, fallbacks: [fallback]} = report

    assert %{
             attempt: 1,
             entity: :window,
             fields: [:name, :layout],
             reason: :stdout_bytes,
             response_limit: 32_010,
             bulk_command: bulk_command,
             bulk_bytes: 32_010,
             individual_commands: 1,
             individual_bytes: 32_010
           } = fallback

    assert commands == bulk_command + 1
    assert bytes > 64_020

    assert {:error, %Error{kind: :resource_limit, details: %{reason: :commands}}, limited} =
             Server.snapshot_with_diagnostics(server,
               max_response_bytes: 32_010,
               max_commands: bulk_command
             )

    assert %{
             commands: ^bulk_command,
             fallbacks: [%{individual_commands: 0, individual_bytes: 0}]
           } = limited

    assert {:ok, %{server_exited: true, pane_exited: true}} =
             OwnedTmux.close(fixture)
  end

  test "capture preserves physical identity, membership context and hostile text without attachment" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    {_, 0} = OwnedTmux.command(fixture, ["new-session", "-d", "-s", "second", "/bin/cat", "--"])
    {_, 0} = OwnedTmux.command(fixture, ["link-window", "-s", "@0", "-t", "$0:5"])
    {_, 0} = OwnedTmux.command(fixture, ["link-window", "-s", "@0", "-t", "$1:7"])
    name = ~S"api-#{pid} $ ; }" <> " λ"
    {_, 0} = OwnedTmux.command(fixture, ["rename-window", "-t", "@0", Format.literal(name)])
    server = server(info)
    assert {:ok, snapshot} = Server.snapshot(server)
    assert snapshot.windows["@0"].name == name
    assert map_size(snapshot.windows) == 2
    assert map_size(snapshot.window_links) == 4
    assert map_size(snapshot.panes) == 2
    assert snapshot.clients == %{}
    assert Enum.map(Snapshot.related(snapshot, :session, "$0", :panes), & &1.id) == ["%0"]
    assert snapshot.sessions["$0"].attached_count == 0
    assert snapshot.panes["%0"].exit_status == nil
    assert Snapshot.related(snapshot, :session, "$0", :active_window).id == "@0"

    assert ["$0", "$1"] ==
             snapshot
             |> Snapshot.sessions()
             |> Selection.where(active_window: [is: [name: name]])
             |> Enum.map(& &1.id)

    assert snapshot.captured_from <= snapshot.captured_until
    assert {:ok, next} = Server.snapshot(server)
    assert next.id != snapshot.id
    assert next.server_instance == snapshot.server_instance
    assert :ok = Snapshot.require_complete!(next, :client)
    assert {:ok, %{pane_exited: true}} = OwnedTmux.close(fixture)
  end

  test "changing topology exhausts finite read attempts instead of returning a partial graph" do
    fixture = start_supervised!({OwnedTmux, []})

    {_, 0} =
      OwnedTmux.command(fixture, [
        "set-hook",
        "-g",
        "after-list-windows",
        "new-window -d /bin/cat --"
      ])

    assert {:error, %Error{kind: :inconsistent_snapshot, details: %{attempts: 2}}} =
             fixture |> OwnedTmux.info() |> server() |> Server.snapshot(attempts: 2)

    assert {:ok, %{pane_exited: true}} = OwnedTmux.close(fixture)
  end

  test "explicit observer clients retain their identity and raw attachment count" do
    fixture = start_supervised!({OwnedTmux, []})
    assert %{pid: client_pid} = OwnedTmux.attach(fixture)
    assert %{pid: second_client_pid} = OwnedTmux.attach(fixture)
    assert {:ok, snapshot} = fixture |> OwnedTmux.info() |> server() |> Server.snapshot()
    clients = Snapshot.items(snapshot, :client)

    assert Enum.map(clients, & &1.pid) |> Enum.sort() ==
             Enum.sort([client_pid, second_client_pid])

    for client <- clients do
      assert client.control_mode
      assert client.height == nil
      assert client.session_id == "$0"
      assert Snapshot.related(snapshot, :client, client.id, :session) == snapshot.sessions["$0"]
    end

    assert snapshot.sessions["$0"].attached_count == 2
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
  end

  test "capture budgets and invalid UTF-8 are explicit errors without truncated success" do
    fixture = start_supervised!({OwnedTmux, []})
    server = fixture |> OwnedTmux.info() |> server()
    assert {:error, %Error{kind: :resource_limit}} = Server.snapshot(server, max_commands: 1)
    assert {:error, %Error{kind: :resource_limit}} = Server.snapshot(server, max_entities: 1)

    root =
      Path.join(
        System.tmp_dir!(),
        "ltx-path-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(root)
    path = root <> "/" <> <<255>>
    :ok = :file.make_dir(path)

    try do
      {_, 0} = OwnedTmux.command(fixture, ["new-window", "-d", "-c", path, "/bin/cat", "--"])
      assert {:error, %Error{kind: :invalid_encoding}} = Server.snapshot(server)
    after
      OwnedTmux.close(fixture)
      :ok = :file.del_dir(path)
      File.rmdir!(root)
    end
  end

  test "retryable command error output consumes the original capture byte budget" do
    fixture = start_supervised!({OwnedTmux, []})
    hook = "display-message -p " <> String.duplicate("x", 180) <> "; select-window -t @999999"
    {_, 0} = OwnedTmux.command(fixture, ["set-hook", "-g", "after-list-windows", hook])

    assert {:error, %Error{kind: :resource_limit}} =
             fixture
             |> OwnedTmux.info()
             |> server()
             |> Server.snapshot(attempts: 3, max_bytes: 400, max_response_bytes: 256)

    assert {:ok, %{pane_exited: true}} = OwnedTmux.close(fixture)
  end

  defp server(info) do
    Server.new(executable: LibTmux.Test.TmuxPath.executable(), socket: info.socket)
  end
end
