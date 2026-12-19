defmodule LibTmux.DomainActionsIntegrationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{
    Codec,
    Command,
    Control,
    Format,
    Pane,
    ProcessIdentity,
    Ref,
    Selection,
    Server,
    Session,
    Snapshot,
    Window,
    WindowLink
  }

  alias LibTmux.Control.Births
  alias LibTmux.Test.{Child, Fifo, OwnedTmux}
  @moduletag :integration
  @moduletag reason: "Qualifies literal input, exact membership and domain actions on owned tmux"

  @tag :server_probe
  test "daemon identity and nested literal replies leave display hooks alone" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = info.server

    try do
      assert {identity, 0} =
               OwnedTmux.command(fixture, ["display-message", "-p", ~S"#{pid} #{start_time}"])

      watch_display_hook(fixture)

      assert {:ok, %{stdout: ^identity}} =
               Server.run(server, Server.probe_command(:daemon_identity))

      assert identity =~ "#{info.server_pid} "

      reply = Server.probe_command({:literal, "workspace #1: changed"})
      conditional = Command.new("if-shell", ["-F", "1", Command.render(reply)])
      assert {:ok, %{stdout: "workspace #1: changed\n"}} = Server.run(server, conditional)
      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])

      for marker <- ["", "two\nlines", String.duplicate("a", 129)] do
        assert_raise ArgumentError, fn -> Server.probe_command({:literal, marker}) end
      end
    after
      close_fixture(fixture, info)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  test "same-client capture binds the screen to its pane and respects the screen byte limit" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)

    try do
      server = info.server
      {:ok, instance} = ProcessIdentity.read(info.server_pid)
      pane = ref(:pane, "%0", instance)
      assert {:ok, %{value: bytes}} = Pane.capture(server, pane, start_line: 0, end_line: 0)
      assert byte_size(bytes) > 0

      assert {"", 0} =
               OwnedTmux.command(fixture, [
                 "set-hook",
                 "-g",
                 "after-display-message",
                 "set-option -s @capture_display ran"
               ])

      options = [verify: :same_client, start_line: 0, end_line: 0, max_bytes: byte_size(bytes)]

      assert {:ok, %{value: ^bytes, details: %{stdout: ^bytes}}} =
               Pane.capture(server, pane, options)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@capture_display"])

      assert {:error, %{kind: :resource_limit}} =
               Pane.capture(server, pane, Keyword.put(options, :max_bytes, 0))

      assert {:error, %{kind: :stale_target, certainty: :observed, details: details}} =
               Pane.capture(server, %{pane | server_instance: "different"}, options)

      refute Map.has_key?(details, :stdout)

      assert {:error, %{kind: :invalid_command, path: [:options, :verify]}} =
               Pane.capture(server, pane, verify: :unknown)
    after
      close_fixture(fixture, info)
    end
  end

  @tag :creation
  test "named detached creation preserves command intent, names and no-start behavior" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = info.server
    cwd = Path.join(Path.dirname(info.socket), ~S"working #{pid}")
    File.mkdir!(cwd)
    name = ~S"work #{pid}"

    try do
      assert {:ok,
              %{
                outcome: :completed,
                value: %{
                  id: session_id,
                  ref: %Ref{entity: :session, id: session_id} = session_ref
                }
              }} =
               Server.new_session(server, name, cwd: cwd, command: {:argv, ["/bin/cat"]})

      snapshot = Server.snapshot!(server)
      assert snapshot.sessions[session_id].name == name
      assert snapshot.sessions[session_id].attached_count == 0
      assert {:ok, session} = Ref.from_observation(snapshot.sessions[session_id])
      assert session_ref == session
      assert field(fixture, session_id, "pane_start_path") == cwd
      assert field(fixture, session_id, "pane_start_command") =~ "--exec-one /bin/cat"
      original_window = Session.active_window(snapshot, snapshot.sessions[session_id]).id

      assert {:error,
              %LibTmux.Action.CompletionError{result: %{outcome: :failed, certainty: :observed}}} =
               Server.new_session(server, name, command: {:argv, ["/bin/cat"]})

      window_name = ~S"logs #{pid}"

      assert %{id: window_id, ref: %Ref{entity: :window, id: window_id} = window_ref} =
               Session.new_window!(server, snapshot.sessions[session_id], window_name,
                 cwd: cwd,
                 command: {:shell, "exec /bin/cat"}
               )

      assert window_ref.server_instance == session.server_instance
      assert field(fixture, window_id, "pane_start_path") == cwd
      assert field(fixture, window_id, "pane_start_command") =~ "exec /bin/cat"

      assert %{id: second_id, ref: %Ref{entity: :window, id: second_id}} =
               Session.new_window!(server, session, window_name, command: {:argv, ["/bin/cat"]})

      assert second_id != window_id

      fresh = Server.snapshot!(server)
      assert fresh.windows[window_id].name == window_name
      assert fresh.windows[second_id].name == window_name
      assert Session.active_window(fresh, fresh.sessions[session_id]).id == original_window
      refute Map.has_key?(snapshot.windows, window_id)

      # Verify hostile after-split-window hook stdout breaks decoding instead of forging a Ref.
      pane_obs = fresh |> Snapshot.panes() |> Selection.one!(window_id: window_id)

      {:ok, %{value: %{id: split_id, ref: %Ref{entity: :pane, id: split_id} = split_ref}}} =
        Pane.split(server, pane_obs, command: {:argv, ["/bin/cat"]})

      assert split_ref.server_instance == session.server_instance

      OwnedTmux.command(fixture, [
        "set-hook",
        "-g",
        "after-split-window",
        ~S"display-message -p FORGED"
      ])

      assert {:error, %LibTmux.Error{kind: :invalid_reply, phase: :parse}} =
               Pane.split(server, pane_obs, command: {:argv, ["/bin/cat"]})

      OwnedTmux.command(fixture, ["set-hook", "-gu", "after-split-window"])

      OwnedTmux.command(fixture, [
        "set-hook",
        "-g",
        "after-new-window",
        ~S"display-message -p FORGED"
      ])

      assert {:error, %LibTmux.Error{kind: :invalid_reply, phase: :parse}} =
               Session.new_window(server, session, "hooked-win", command: {:argv, ["/bin/cat"]})

      OwnedTmux.command(fixture, ["set-hook", "-gu", "after-new-window"])

      OwnedTmux.command(fixture, [
        "set-hook",
        "-g",
        "after-new-session",
        ~S"display-message -p FORGED"
      ])

      assert {:error, %LibTmux.Error{kind: :invalid_reply, phase: :parse}} =
               Server.new_session(server, "hooked-sess", command: {:argv, ["/bin/cat"]})

      OwnedTmux.command(fixture, ["set-hook", "-gu", "after-new-session"])

      missing = %{server | socket: info.socket <> "-missing"}

      assert {:error, %LibTmux.Action.CompletionError{result: %{outcome: :failed}}} =
               Server.new_session(missing, "absent")

      assert {:error, %{kind: :command_error, certainty: :no_write}} =
               Session.new_window(missing, session, "absent")

      refute File.exists?(missing.socket)
    after
      close_fixture(fixture, info)
    end
  end

  for lane <- [:one_shot, :control] do
    @tag lane: lane
    @tag :command_intent
    test "explicit command intent preserves argv and process behavior through #{lane}", %{
      lane: lane
    } do
      fixture = start_supervised!({OwnedTmux, []})
      info = OwnedTmux.info(fixture)
      directory = Path.dirname(info.socket)
      program = Path.join(directory, "argv-probe")
      peer_path = Path.join(directory, "argv-peer")
      cwd = Path.join(directory, "working directory")
      File.mkdir!(cwd)

      assert {_, 0} =
               System.cmd(
                 System.find_executable(System.get_env("CC", "cc")),
                 [
                   "-std=c11",
                   "-O2",
                   "-Wall",
                   "-Wextra",
                   "-Werror",
                   "-o",
                   program,
                   Path.join(__DIR__, "support/split_argv.c")
                 ],
                 stderr_to_stdout: true
               )

      names = ["argv-probe", "space ; $value ' ", "-argv=probe"]
      for name <- tl(names), do: File.ln_s!(program, Path.join(directory, name))
      value = ~S"$literal ; #{pid}" <> <<255, 10>>
      fallback = Path.join(directory, "executable-text")
      File.write!(fallback, ~S(exec "$LIBTMUX_ARGV_PROGRAM" fallback "$@") <> "\n")
      File.chmod!(fallback, 0o755)

      for {key, value} <- [
            {"PATH", directory},
            {"LIBTMUX_ARGV_SOCKET", peer_path},
            {"LIBTMUX_ARGV_VALUE", value},
            {"LIBTMUX_ARGV_PROGRAM", program}
          ],
          do:
            assert(
              {_, 0} = OwnedTmux.command(fixture, ["set-environment", "-t", "$0", key, value])
            )

      for {name, value} <- [
            {"default-shell", "/bin/sh"},
            {"default-command", ~S(exec "$LIBTMUX_ARGV_PROGRAM")},
            {"remain-on-exit", "on"}
          ],
          do: assert({_, 0} = OwnedTmux.command(fixture, ["set-option", "-t", "$0", name, value]))

      {:ok, listener} = :socket.open(:local, :stream, :default)
      :ok = :socket.bind(listener, %{family: :local, path: peer_path})
      :ok = :socket.listen(listener)
      server = %{info.server | env: %{"PATH" => directory}}
      {:ok, instance} = ProcessIdentity.read(info.server_pid)
      pane = ref(:pane, "%0", instance)
      hostile = ["", "a b", ~S(" ' ; $HOME #{pid}), <<255, 10, 13, 92>>, "λ", "end;"]

      try do
        with_lane(lane, server, fn connection ->
          cases =
            Enum.map(names, &{{:argv, [&1]}, [&1]}) ++
              [
                {{:argv, [fallback]}, [program, "fallback"]},
                {{:argv, [fallback, "tail"]}, [program, "fallback", "tail"]},
                {{:argv, [program | hostile]}, [program | hostile]},
                {{:argv, [program | List.duplicate("x", 63)]},
                 [program | List.duplicate("x", 63)]},
                {{:shell, ~S(exec "$LIBTMUX_ARGV_PROGRAM" 'shell arg' "$LIBTMUX_ARGV_VALUE")},
                 [program, "shell arg", value]},
                {:default, [program]}
              ]

          for {command, expected} <- cases do
            assert %{id: created} =
                     Pane.split!(connection, pane, command: command, cwd: cwd)

            try do
              {:ok, peer} = :socket.accept(listener, 750)
              {:ok, <<size::32>>} = :socket.recv(peer, 4, 750)
              assert size <= 131_072

              {:ok, <<argc::32, pid::32, parent::32, group::32, strings::binary>>} =
                :socket.recv(peer, size, 750)

              assert argc == length(expected)

              assert :binary.split(strings, <<0>>, [:global]) ==
                       expected ++ [cwd, value, directory, "/bin/sh", ""]

              assert parent == info.server_pid
              assert group == pid
              assert Integer.to_string(pid) == field(fixture, created, "pane_pid")
              watch = OwnedTmux.watch_processes([pid])
              assert :ok = :socket.send(peer, <<23>>)
              assert :ok = OwnedTmux.await_pane_exit(fixture, created)
              assert :ok = OwnedTmux.await_exit(watch)
              assert field(fixture, created, "pane_dead_status") == "23"
            after
              assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", created])
            end
          end

          assert %{id: created} =
                   Pane.split!(connection, pane, command: :empty)

          try do
            assert field(fixture, created, "pane_tty") == ""
            assert field(fixture, created, "pane_pid") in ["", "0"]
          after
            assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", created])
          end

          denied = Path.join(directory, "not-executable")
          File.write!(denied, "exit 0\n")

          for name <- ["missing-program", denied] do
            assert %{id: created} =
                     Pane.split!(connection, pane, command: {:argv, [name]})

            try do
              assert :ok = OwnedTmux.await_pane_exit(fixture, created)
              assert field(fixture, created, "pane_dead_status") == "1"
            after
              assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", created])
            end
          end
        end)
      after
        :socket.close(listener)
        close_fixture(fixture, info)
      end
    end

    @tag lane: lane
    test "rename and split preserve physical targets and session context through #{lane}", %{
      lane: lane
    } do
      fixture = start_supervised!({OwnedTmux, []})
      info = OwnedTmux.info(fixture)
      server = info.server
      {:ok, instance} = ProcessIdentity.read(info.server_pid)
      pane = ref(:pane, "%0", instance)
      window = ref(:window, "@0", instance)
      session = ref(:session, "$1", instance)

      assert {_, 0} =
               OwnedTmux.command(fixture, ["new-session", "-d", "-s", "second", "/bin/cat", "--"])

      for index <- [7, 8],
          do:
            assert(
              {_, 0} =
                OwnedTmux.command(fixture, ["link-window", "-s", "@0", "-t", "$1:#{index}"])
            )

      assert {_, 0} =
               OwnedTmux.command(fixture, [
                 "set-option",
                 "-w",
                 "-t",
                 "@0",
                 "automatic-rename",
                 "off"
               ])

      assert {_, 0} =
               OwnedTmux.command(fixture, ["resize-window", "-t", "@0", "-x", "100", "-y", "40"])

      assert {:ok, before} = Server.snapshot(server)
      name = ~S"name #{pid} $HOME ; } ' " <> "λ"

      normalized =
        if field(fixture, "$0", "version") in ["3.3", "3.3a", "3.4"],
          do: String.replace(name, "$HOME", "\\$HOME"),
          else: name

      try do
        with_lane(lane, server, fn connection ->
          assert {:ok, %{outcome: :completed, value: :ok, certainty: :acknowledged}} =
                   Window.rename(connection, window, name, session: session)

          assert field(fixture, "$1:@0", "window_name") == normalized
          assert field(fixture, "$0:@0", "window_name") == normalized
          assert before.windows["@0"].name != name

          assert {:ok, %{outcome: :completed, value: :ok}} =
                   Session.rename(connection, session, name)

          assert field(fixture, "$1", "session_name") == normalized

          assert {:ok, %{outcome: :completed, value: %{id: created, ref: created_ref}}} =
                   Pane.split(connection, pane,
                     session: session,
                     axis: :horizontal,
                     size: {:percent, 25},
                     command: {:argv, ["/bin/cat", "--"]}
                   )

          assert created != pane.id
          refute Map.has_key?(before.panes, created)
          assert before.server_instance == instance

          assert created_ref == ref(:pane, created, instance)

          assert field(fixture, "$1:.#{created}", "window_id") == "@0"
          assert field(fixture, created, "pane_width") == "25"

          assert {_, 0} =
                   OwnedTmux.command(fixture, [
                     "set-option",
                     "-t",
                     session.id,
                     "default-command",
                     "exec /bin/cat"
                   ])

          assert %{id: empty} =
                   Pane.split!(connection, pane, command: :empty, session: session)

          try do
            assert field(fixture, empty, "pane_pid") in ["", "0"]
            assert field(fixture, empty, "pane_tty") == ""

            for options <- [[], [command: :default]] do
              assert %{id: default} =
                       Pane.split!(connection, pane, options ++ [session: session])

              pid = field(fixture, default, "pane_pid") |> String.to_integer()
              assert pid > 0
              assert {:ok, _identity} = ProcessIdentity.read(pid)
              assert field(fixture, default, "pane_start_command") =~ "exec /bin/cat"
            end
          after
            # Empty panes have no usable PID; remove them before process-exit watchers.
            assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", empty])
          end

          assert {ids, 0} = OwnedTmux.command(fixture, ["list-panes", "-a", "-F", ~S"#{pane_id}"])
          refute empty in String.split(ids)

          assert {:error, %{kind: :stale_target, certainty: :no_write}} =
                   Pane.split(connection, %{pane | server_instance: "old"})

          assert {:error, %{kind: :stale_target, certainty: :no_write}} =
                   Pane.split(connection, pane, session: %{session | server_instance: "old"})

          for index <- [7, 8],
              do:
                assert(
                  {_, 0} = OwnedTmux.command(fixture, ["unlink-window", "-t", "$1:#{index}"])
                )

          split_error =
            assert_raise LibTmux.Action.CompletionError, fn ->
              Pane.split!(connection, pane, session: session)
            end

          assert %{outcome: :failed, value: nil, transport: ^lane} = split_error.result

          rename_error =
            assert_raise LibTmux.Action.CompletionError, fn ->
              Window.rename!(connection, window, "must not rename", session: session)
            end

          assert %{outcome: :failed, value: nil, transport: ^lane} = rename_error.result

          assert field(fixture, "$0:@0", "window_name") == normalized

          dead = created_ref || ref(:pane, created, instance)
          pid = field(fixture, created, "pane_pid") |> String.to_integer()
          watch = OwnedTmux.watch_processes([pid])
          assert {_, 0} = OwnedTmux.command(fixture, ["kill-pane", "-t", created])
          assert :ok = OwnedTmux.await_exit(watch)

          assert {:error, %LibTmux.Action.CompletionError{result: %{outcome: :failed}}} =
                   Pane.send_text(connection, dead, "must not retarget")

          assert {:error, %{kind: :invalid_command, certainty: :no_write}} =
                   Window.rename(connection, window, "bad\n%begin 1 2 1")

          assert field(fixture, "$0:@0", "window_name") == normalized
          if lane == :control, do: assert({:ok, %{phase: :ready}} = Control.status(connection))

          if lane == :one_shot do
            assert {:error, %LibTmux.Action.CompletionError{result: %{outcome: :failed}}} =
                     Pane.capture(connection, dead)

            assert {_, 0} =
                     OwnedTmux.command(fixture, [
                       "set-hook",
                       "-g",
                       "after-rename-window",
                       "display-message -p diagnostic"
                     ])

            assert {:error, %{kind: :invalid_reply, certainty: :acknowledged, details: details}} =
                     Window.rename(connection, window, "renamed with hook")

            assert details.stdout == "diagnostic\n"
            assert details.stderr == ""
            assert details.exit_status == 0
            assert details.cleanup == :retired
            assert field(fixture, "$0:@0", "window_name") == "renamed with hook"
          end
        end)
      after
        close_fixture(fixture, info)
      end
    end

    @tag lane: lane
    @tag :input_bytes
    test "literal bytes and named keys reach a raw pane through #{lane}", %{lane: lane} do
      fixture = start_supervised!({OwnedTmux, []})
      info = OwnedTmux.info(fixture)
      server = info.server
      {:ok, instance} = ProcessIdentity.read(info.server_pid)
      pane = ref(:pane, "%0", instance)
      path = Path.join(Path.dirname(info.socket), "pane-input")
      peer = Fifo.open(path)

      # A raw pane: it reports in over the named pipe, asks tmux for the cursor
      # position and forwards every byte it receives.
      program = Child.argv([{:raw_pane, path}])
      started = Child.deadline(750)

      try do
        with_lane(lane, server, fn connection ->
          assert {:ok, %{outcome: :completed, value: %{id: id, ref: created_ref}}} =
                   Pane.split(connection, pane, command: {:argv, program})

          assert {:ok, "R"} = Fifo.recv(peer, 1, started)
          assert {:ok, "\e[3;1R"} = Fifo.recv(peer, 6, 750)
          target = if lane == :control, do: created_ref, else: ref(:pane, id, instance)
          assert :ok = Pane.send_text!(connection, target, "")
          bytes = ~S"Enter C-c #{pid}; $HOME" <> <<92, 0, 255, 9, 10, 13>> <> "λ"
          assert :ok = Pane.send_text!(connection, target, bytes)
          assert {:ok, ^bytes} = Fifo.recv(peer, byte_size(bytes), 750)

          for size <- [246, 247, 995] do
            bytes = binary_part(:binary.copy(<<0, 255, 97, 10>>, 255), 0, size)

            assert {:ok, %{outcome: :completed, value: :ok}} =
                     Pane.send_text(connection, target, bytes)

            assert {:ok, ^bytes} = Fifo.recv(peer, size, 750)
          end

          for size <- [996, 1020, 1021] do
            assert {:error, %{kind: :invalid_command, path: [:text], certainty: :no_write}} =
                     Pane.send_text(connection, target, :binary.copy("x", size))
          end

          assert :ok =
                   Pane.send_keys!(connection, target, [
                     "Enter",
                     "C-a",
                     "M-x",
                     "Up",
                     "C-Left",
                     "S-F5"
                   ])

          keys = "\r\x01\ex\e[A\e[1;5D\e[15;2~"
          assert {:ok, ^keys} = Fifo.recv(peer, byte_size(keys), 750)

          assert {:ok, %{outcome: :completed, value: captured, details: %{cleanup: :retired}}} =
                   Pane.capture(server, target, start_line: 0, end_line: 1)

          assert captured == "%begin 9 8 1\n%end 9 8 1\n"
          assert {:error, %{kind: :resource_limit}} = Pane.capture(server, target, max_bytes: 0)

          if lane == :control,
            do:
              assert({:error, %{kind: :unsupported_transport}} = Pane.capture(connection, target))
        end)
      after
        Fifo.close(peer)
        close_fixture(fixture, info)
      end
    end
  end

  for lane <- [:one_shot, :control] do
    @tag lane: lane
    @tag :resize
    test "resizes exact windows and panes through #{lane}", %{lane: lane} do
      fixture = start_supervised!({OwnedTmux, []})
      info = OwnedTmux.info(fixture)
      server = info.server

      try do
        before = Server.snapshot!(server)
        {:ok, session} = Ref.from_observation(before.sessions["$0"])
        {:ok, window} = Ref.from_observation(before.windows["@0"])
        {:ok, pane} = Ref.from_observation(before.panes["%0"])

        with_lane(lane, server, fn connection ->
          assert {:ok, %{outcome: :completed, transport: ^lane, value: :ok}} =
                   Window.resize(connection, window, width: 104, height: 32, session: session)

          assert %{id: other} =
                   Pane.split!(connection, pane,
                     axis: :horizontal,
                     command: {:argv, ["/bin/cat"]}
                   )

          assert :ok = Pane.resize!(connection, pane, width: 35, session: session)
          assert :ok = Window.resize!(connection, window, height: 33)

          assert %{id: below} = Pane.split!(connection, pane, command: {:argv, ["/bin/cat"]})
          assert :ok = Pane.resize!(connection, pane, height: 12)

          after_resize = Server.snapshot!(server)
          assert %Window{width: 104, height: 33} = after_resize.windows[window.id]
          assert %Pane{width: 35, height: 12} = after_resize.panes[pane.id]
          assert %Pane{width: 68, height: 33} = after_resize.panes[other]
          assert %Pane{width: 35, height: 20} = after_resize.panes[below]
          assert before.windows[window.id].width != after_resize.windows[window.id].width

          stale = %{pane | server_instance: "different-daemon"}

          assert {:error, %{kind: :stale_target, certainty: :no_write}} =
                   Pane.resize(connection, stale, width: 20)

          assert {:error, %{kind: :invalid_target, certainty: :no_write}} =
                   Window.resize(connection, pane, width: 20)

          assert {:error, %{kind: :invalid_command, certainty: :no_write}} =
                   Pane.resize(connection, pane, width: 0)

          assert {:error, %{kind: :invalid_command, certainty: :no_write}} =
                   Window.resize(connection, window, [])
        end)
      after
        close_fixture(fixture, info)
        refute File.exists?(Path.dirname(info.socket))
      end
    end
  end

  @tag :window_membership
  test "links and unlinks exact indexes while keeping other memberships and panes" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = info.server

    try do
      %{id: south_id} =
        Server.new_session!(server, "south", command: {:argv, ["/bin/cat"]})

      before = Server.snapshot!(server)
      {:ok, north_window} = Ref.from_observation(before.windows["@0"])
      {:ok, south_window} = Ref.from_observation(before.windows["@1"])
      {:ok, south_session} = Ref.from_observation(before.sessions[south_id])
      original = {"$0", 0, north_window.id}
      south = {south_id, 0, south_window.id}
      seven = {south_id, 7, north_window.id}
      eight = {south_id, 8, north_window.id}

      for {hook, channel} <- [{"window-linked", "linked"}, {"window-unlinked", "unlinked"}] do
        assert {"", 0} =
                 OwnedTmux.command(fixture, ["set-hook", "-g", hook, "wait-for -S #{channel}"])
      end

      assert :ok = Window.link!(server, north_window, south_session, 7)
      assert {"", 0} = OwnedTmux.command(fixture, ["wait-for", "linked"])
      assert :ok = Window.link!(server, north_window, south_session, 8)

      assert {:error, %LibTmux.Action.CompletionError{result: %{outcome: :failed}}} =
               Window.link(server, north_window, south_session, 0)

      linked = Server.snapshot!(server)

      assert Enum.sort(Map.keys(linked.window_links)) ==
               Enum.sort([original, south, seven, eight])

      assert linked.window_links[south].active
      {:ok, old_seven} = Ref.from_observation(linked.window_links[seven])
      {:ok, old_eight} = Ref.from_observation(linked.window_links[eight])
      {:ok, last} = Ref.from_observation(linked.window_links[original])
      watch_display_hook(fixture)

      assert :ok = WindowLink.unlink!(server, old_seven)
      assert {"", 0} = OwnedTmux.command(fixture, ["wait-for", "unlinked"])
      assert :ok = Window.rename!(server, north_window, "7")

      assert {:error, %{kind: :stale_target, certainty: :no_write}} =
               WindowLink.unlink(server, old_seven)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])

      assert :ok = Window.link!(server, south_window, south_session, 7)

      assert {:error, %{kind: :stale_target, certainty: :no_write}} =
               WindowLink.unlink(server, old_seven)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])

      assert :ok = WindowLink.unlink!(server, old_eight)

      assert {:error,
              %LibTmux.Action.CompletionError{
                result: %{outcome: :failed, certainty: :observed, details: %{stderr: stderr}}
              }} = WindowLink.unlink(server, last)

      assert stderr =~ "window only linked to one session"

      final = Server.snapshot!(server)
      replacement = {south_id, 7, south_window.id}
      assert Enum.sort(Map.keys(final.window_links)) == Enum.sort([original, south, replacement])

      assert Map.new(final.panes, fn {id, pane} -> {id, pane.pid} end) ==
               Map.new(before.panes, fn {id, pane} -> {id, pane.pid} end)

      refute Map.has_key?(before.window_links, seven)
      assert Map.has_key?(linked.window_links, eight)
    after
      close_fixture(fixture, info)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  @tag :window_membership
  test "a stale server identity refuses unlink without running a display hook" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = info.server

    try do
      snapshot = Server.snapshot!(server)
      {:ok, link} = Ref.from_observation(snapshot.window_links[{"$0", 0, "@0"}])
      watch_display_hook(fixture)

      assert {:error, %{kind: :stale_target, certainty: :no_write}} =
               WindowLink.unlink(server, %{link | server_instance: "different-daemon"})

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])
    after
      close_fixture(fixture, info)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  @tag :window_membership
  test "exact actions refuse changes that tmux would propagate to a session group" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = info.server

    try do
      assert {_, 0} =
               OwnedTmux.command(fixture, ["new-session", "-d", "-t", "fixture", "-s", "peer"])

      %{id: source_id} = Server.new_session!(server, "source", command: {:argv, ["/bin/cat"]})
      before = Server.snapshot!(server)
      {:ok, peer} = Ref.from_observation(before.sessions["$1"])
      source_window = Session.active_window(before, before.sessions[source_id])
      {:ok, source} = Ref.from_observation(source_window)
      {:ok, grouped_link} = Ref.from_observation(before.window_links[{peer.id, 0, "@0"}])
      watch_display_hook(fixture)

      assert {:error, %{kind: :grouped_session, certainty: :no_write}} =
               Window.link(server, source, peer, 7)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])

      assert {:error, %{kind: :grouped_session, certainty: :no_write}} =
               WindowLink.unlink(server, grouped_link)

      assert {"", 0} = OwnedTmux.command(fixture, ["show-options", "-sqv", "@display_witness"])
      assert Server.snapshot!(server).window_links == before.window_links
    after
      close_fixture(fixture, info)
      refute File.exists?(Path.dirname(info.socket))
    end
  end

  defp watch_display_hook(fixture) do
    assert {"", 0} =
             OwnedTmux.command(fixture, [
               "set-hook",
               "-g",
               "after-display-message",
               "set-option -s @display_witness fired"
             ])
  end

  defp ref(entity, id, instance) do
    {:ok, ref} = Ref.new(entity, id, instance)
    ref
  end

  defp field(fixture, target, field) do
    assert {encoded, 0} =
             OwnedTmux.command(
               fixture,
               Command.argv(
                 Command.new("display-message", ["-p", "-t", target, Format.field(field)])
               )
             )

    assert {:ok, value} = Codec.decode_field(encoded, :bytes, encoding: :escaped_v1)
    value
  end

  defp with_lane(:one_shot, server, callback), do: callback.(server)

  defp with_lane(:control, server, callback) do
    assert {:ok, watch} =
             Control.with_connection(
               [server: server, session: {:existing, "$0"}, lane: :host_qualified, timeout: 800],
               fn control ->
                 callback.(control)
                 {:ok, %{roles: %{guardian: guardian}}} = Births.snapshot(control.endpoint.births)
                 state = :sys.get_state(guardian, 500)
                 {:os_pid, helper} = Port.info(state.handle, :os_pid)
                 OwnedTmux.watch_processes([helper, state.child])
               end
             )

    assert :ok = OwnedTmux.await_exit(watch)
  end

  defp close_fixture(fixture, info) do
    assert {text, 0} = OwnedTmux.command(fixture, ["list-panes", "-a", "-F", ~S"#{pane_pid}"])
    pids = text |> String.split() |> Enum.map(&String.to_integer/1)
    watch = OwnedTmux.watch_processes([info.server_pid, info.helper_pid | pids])
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
    assert :ok = OwnedTmux.await_exit(watch)
  end
end
