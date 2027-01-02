defmodule LibTmux.ProgramIntegrationTest do
  use ExUnit.Case, async: false

  alias LibTmux.{Command, Deadline, Pane, Program, Ref, Selection, Server, Snapshot}
  alias LibTmux.Test.{Processes, TmuxPath}

  @moduletag :integration

  # The release alone decides, so a newer tmux the registry lacks fails here.
  @supported (with executable when is_binary(executable) <- TmuxPath.available(),
                   {"tmux " <> version, 0} <- System.cmd(executable, ["-V"]) do
                Program.require_release(String.trim(version)) == :ok
              else
                _ -> false
              end)

  # From tmux 3.8a an emptied pane has no terminal.
  @drops_terminal @supported and
                    System.cmd(TmuxPath.executable(), ["-V"]) != {"tmux 3.8\n", 0}

  @keeps_terminal @supported and not @drops_terminal

  describe "on tmux 3.8 or newer" do
    @describetag skip: if(@supported, do: false, else: "requires tmux 3.8 or newer")

    test "owning run returns the exit and removes its pane" do
      with_program_server(fn server, target ->
        directory = Path.dirname(server.socket)
        argv = ["/bin/sh", "-c", ~S(/bin/pwd -P; printf '%s' "$WITNESS"; exit 23)]

        assert {:ok, %{exit: {:status, 23}, screen: screen, pane_cleanup: :removed}} =
                 Program.run(
                   server,
                   target,
                   argv,
                   cwd: directory,
                   env: %{"WITNESS" => "run $HOME ;"},
                   axis: :horizontal,
                   size: {:cells, 60}
                 )

        assert screen =~ directory
        assert screen =~ "run $HOME ;"
        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "a run reports exit 7 and a signal, and removes only its own pane" do
      with_program_server(fn server, target ->
        %{id: bystander} =
          Server.new_session!(server, "bystander", command: {:argv, ["/bin/cat"]})

        panes = pane_ids(server)

        assert {:ok, %{exit: {:status, 7}, pane_cleanup: :removed}} =
                 Program.run(server, target, ["/bin/sh", "-c", "exit 7"])

        assert {:ok, %{exit: {:signal, 9}, pane_cleanup: :removed}} =
                 Program.run(server, target, ["/bin/sh", "-c", ~S(kill -KILL "$$")])

        # The launcher's own status for a replaced pane.
        assert {:ok, %{exit: {:status, 121}, screen: screen, pane_cleanup: :removed}} =
                 Program.run(server, target, ["/bin/sh", "-c", "echo mine; exit 121"])

        assert screen =~ "mine"
        assert pane_ids(server) == panes
        sessions = server |> Server.snapshot!() |> Snapshot.sessions() |> Enum.map(& &1.id)
        assert bystander in sessions
      end)
    end

    test "two application panes render the same screen and report distinct exits" do
      with_program_server(fn server, target ->
        source = ~S"""
        /bin/stty -echo || exit 125
        printf 'ready'
        IFS= read -r token || exit 125
        printf '%s\n' "$token" > "$1" || exit 125
        printf '\r\033[Kprogress %s\r\033[Kdone' "$2"
        exit "$3"
        """

        observations =
          for {job, status} <- [{"A", 0}, {"B", 7}] do
            receipt = Path.join(Path.dirname(server.socket), "receipt-#{job}")
            argv = ["/bin/sh", "-c", source, "job", receipt, job, Integer.to_string(status)]
            assert {:ok, program} = Program.start(server, target, argv)
            identities = Enum.map([program.pid, program.launcher], &Processes.identity!/1)

            assert {:ok, _} = Pane.wait_for_text(server, program.pane, "ready", timeout: 2_000)
            token = "input #{job}; $HOME"
            assert :ok = Program.send_text(program, token)
            assert :ok = Program.send_keys(program, ["Enter"])

            assert {:ok, %{exit: exit, screen: screen, cleanup: :retired}} = await(program)
            assert File.read!(receipt) == token <> "\n"
            assert String.trim_trailing(screen) == "done"
            assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 2_000)
            assert :ok = Processes.await_exit(identities)
            {program.pane.id, screen, exit}
          end

        [{pane_a, screen_a, exit_a}, {pane_b, screen_b, exit_b}] = observations
        refute pane_a == pane_b
        assert screen_a == screen_b
        assert exit_a == {:status, 0}
        assert exit_b == {:status, 7}

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "owning run confirms timeout cancellation and removes its accepted pane" do
      with_program_server(fn server, target ->
        fifo = Path.join(Path.dirname(server.socket), "wait-for-writer")
        {_, 0} = System.cmd("mkfifo", [fifo])

        assert {:error, %{kind: :program_timeout, phase: :run, details: %{cleanup: cleanup}}} =
                 Program.run(
                   server,
                   target,
                   ["/bin/cat", fifo],
                   timeout: 600,
                   cleanup_timeout: 2_000
                 )

        assert {:ok, %{exit: {:signal, 15}, cleanup: :retired, pane_cleanup: :removed}} =
                 cleanup

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "runs at the owned server socket path limit" do
      parent = TmuxPath.private_directory("/tmp", "program-root")
      on_exit(fn -> File.rm_rf!(parent) end)
      socket_suffix = "/libtmux-0000000000000000/tmux.sock"
      padding = 107 - byte_size(parent <> "/" <> socket_suffix)
      root = Path.join(parent, String.duplicate("x", padding))
      File.mkdir!(root)

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          assert byte_size(server.socket) == 107
          assert {:ok, _report} = Program.capabilities(server, target)

          assert {:ok, %{exit: {:status, 0}, pane_cleanup: :removed}} =
                   Program.run(server, target, ["/usr/bin/true"])
        end,
        root: root
      )
    end

    test "a close retry consumes a handle after its pane was removed before timeout" do
      {executable, noise} = late_removal_tmux()

      with_program_server(executable, fn server, target ->
        {:ok, program} = Program.start(server, target, ["/usr/bin/true"])
        assert {:ok, %{exit: {:status, 0}}} = await(program)

        assert {:error, %{kind: :timeout, details: %{handle: ^program}}} =
                 Program.close(program, 500)

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
        {lease, _ticket} = program.lease
        assert Process.alive?(lease)

        File.touch!(noise)

        assert {:error, %{kind: :program_pane_unavailable, details: %{handle: ^program}}} =
                 Program.close(program, 2_000)

        assert Process.alive?(lease)

        assert {:ok, %{exit: {:status, 0}, pane_cleanup: :removed}} =
                 Program.close(program, 2_000)

        refute Process.alive?(lease)
        refute Process.alive?(program.owner)
        refute lease in Task.Supervisor.children(LibTmux.Program.Supervisor)
      end)
    end

    test "a fast replacement cannot lend its screen or be removed by an older handle" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/usr/bin/printf", "original"])
        assert {:ok, %{exit: {:status, 0}, screen: screen}} = await(program)
        assert screen =~ "original"

        assert {:ok, _} =
                 Server.run(
                   server,
                   Command.new("respawn-pane", [
                     "-k",
                     "-t",
                     program.pane.id,
                     "/usr/bin/printf",
                     "replacement"
                   ])
                 )

        assert {:ok, %{exit: {:status, 0}, screen: {:error, %{kind: :program_pane_unavailable}}}} =
                 await(program)

        assert {:error, %{kind: :program_pane_unavailable, certainty: :no_write}} =
                 Program.close(program, 2_000)

        assert {:ok, %{value: replacement}} = Pane.capture(server, program.pane)
        assert replacement =~ "replacement"
      end)
    end

    # From tmux 3.8a an emptied pane reads as neither dead nor exited, so only
    # the launcher can report how the program ended.
    test "emptying the pane keeps the program's exit and leaves the pane in place" do
      with_program_server(fn server, target ->
        for state <- [:running, :exited] do
          argv = if state == :running, do: ["/bin/sleep", "60"], else: ["/bin/sh", "-c", "exit 7"]
          {:ok, program} = Program.start(server, target, argv)
          if state == :exited, do: assert({:ok, %{exit: {:status, 7}}} = await(program))

          empty = Command.new("respawn-pane", ["-k", "-E", "-t", program.pane.id])
          assert {:ok, _} = Server.run(server, empty)
          snapshot = Server.snapshot!(server)
          assert {:ok, %{pid: nil}} = Snapshot.fetch(snapshot, :pane, program.pane.id)

          started = System.monotonic_time(:millisecond)
          assert {:ok, %{exit: exit, screen: {:error, error}}} = Program.await(program, 10_000)
          assert System.monotonic_time(:millisecond) - started < 5_000
          assert error.kind == :program_pane_unavailable

          case state do
            :running -> assert {:signal, _} = exit
            :exited -> assert exit == {:status, 7}
          end

          panes = pane_ids(server)
          assert program.pane.id in panes

          assert {:error, %{kind: :program_pane_unavailable, certainty: :no_write}} =
                   Program.close(program, 10_000)

          assert System.monotonic_time(:millisecond) - started < 5_000
          assert pane_ids(server) == panes
        end
      end)
    end

    for {name, flags} <- [{"respawned", []}, {"emptied", ["-E"]}] do
      @flags flags

      test "closing programs whose panes were #{name} frees their slots" do
        with_program_server(fn server, target ->
          for _ <- 1..17 do
            assert {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
            replace_pane(server, program.pane, @flags)
            panes = pane_ids(server)

            assert {:error, %{kind: :program_pane_unavailable}} = Program.close(program, 10_000)
            assert pane_ids(server) == panes
            assert program.pane.id in panes
            tmux!(server, "kill-pane", ["-t", program.pane.id])
          end

          assert {:ok, %{exit: {:status, 7}, pane_cleanup: :removed}} =
                   Program.run(server, target, ["/bin/sh", "-c", "exit 7"])
        end)
      end
    end

    test "a run whose pane was replaced frees its slot" do
      with_program_server(fn server, target ->
        run =
          Task.async(fn -> Program.run(server, target, ["/bin/sleep", "60"], timeout: 20_000) end)

        pane = wait_for_live_program(server, target, Deadline.new(10_000))
        assert [_lease] = Task.Supervisor.children(LibTmux.Program.Supervisor)
        replace_pane(server, pane, [])

        assert {:error, %{kind: :program_pane_unavailable, details: details}} =
                 Task.await(run, 30_000)

        assert %{application: %{exit: {:signal, _}}, pane_cleanup: :replaced} = details
        refute Map.has_key?(details, :handle)
        assert [] = Task.Supervisor.children(LibTmux.Program.Supervisor)
        assert pane.id in pane_ids(server)
      end)
    end

    test "an uncertain reply about a replaced pane keeps the slot" do
      {executable, fault} = uncertain_tmux()

      with_program_server(executable, fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
        {lease, _ticket} = program.lease
        replace_pane(server, program.pane, [])

        for {reply, timeout} <- [cut: 10_000, failed: 10_000, other_daemon: 10_000, late: 1_000] do
          File.write!(fault, Atom.to_string(reply))

          assert {:error, %{details: %{handle: ^program} = details}} =
                   Program.close(program, timeout)

          refute Map.has_key?(details, :pane_cleanup)
          assert Process.alive?(lease), "a #{reply} reply freed the slot"
        end

        File.rm!(fault)

        assert {:error, %{kind: :program_pane_unavailable, details: %{pane_cleanup: :replaced}}} =
                 Program.close(program, 10_000)

        refute_slot(program)
        assert {:error, %{kind: :program_result_unproved}} = Program.close(program, 10_000)
        assert program.pane.id in pane_ids(server)
      end)
    end

    test "a reply without the receipt is no removal, and the program keeps its slot" do
      {executable, fault} = uncertain_tmux()

      with_program_server(executable, fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
        {lease, _ticket} = program.lease

        for {reply, kind} <- [noise: :invalid_reply, refused: :program_pane_unavailable] do
          File.write!(fault, Atom.to_string(reply))

          assert {:error, %{kind: ^kind, details: %{handle: ^program} = details}} =
                   Program.close(program, 10_000)

          refute Map.has_key?(details, :pane_cleanup)
          assert Process.alive?(lease)
          assert program.pane.id in pane_ids(server)
        end

        File.rm!(fault)
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
        refute_slot(program)
      end)
    end

    # tmux runs no hook for a respawn that a hook makes, so the mark's option
    # stays set.
    for {name, flags} <- [{"respawned without a command", []}, {"emptied", ["-E"]}] do
      @flags flags

      test "a pane that a hook of the user #{name} is refused, kept and frees the slot" do
        with_program_server(fn server, target ->
          for state <- [:running, :exited] do
            source =
              if state == :running, do: "echo mine; exec sleep 60", else: "echo mine; exit 3"

            {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
            if state == :exited, do: assert({:ok, %{exit: {:status, 3}}} = await(program))
            id = program.pane.id
            replace_from_hook(server, target, program.pane, @flags)
            # The launcher of the new pane finds no socket and ends.
            if @flags == [],
              do: wait_for_held_pane(server, program, "1:121", Deadline.new(10_000))

            emptied = tmux!(server, "display-message", ["-p", "-t", id, ~S(#{pane_tty})]) == "\n"
            if not emptied, do: keep_origin(server, program.pane)

            assert {:error, %{kind: :program_pane_unavailable}} = Program.screen(program, 10_000)
            assert {:ok, %{exit: exit, screen: {:error, error}}} = Program.await(program, 10_000)
            assert error.kind == :program_pane_unavailable

            case state do
              :running -> assert {:signal, _} = exit
              :exited -> assert exit == {:status, 3}
            end

            mark = ["-pqv", "-t", id, "@libtmux_program_generation"]
            assert tmux!(server, "show-options", mark) == program.generation <> "\n"

            assert {:error, %{details: %{pane_cleanup: :replaced}}} =
                     Program.close(program, 10_000)

            refute_slot(program)
            assert id in pane_ids(server)
            tmux!(server, "kill-pane", ["-t", id])
          end
        end)
      end
    end

    # tmux 3.8 keeps an emptied pane's terminal name and exit status.
    @tag skip: if(@keeps_terminal, do: false, else: "requires tmux 3.8")
    test "a pane respawned and then emptied by hooks of the user is refused" do
      # A hangup ends the second launcher, or tmux exits 1 before it starts.
      for {hangup, ended} <- [{"SIG_DFL", ":1"}, {"_exit", "1:"}] do
        with_program_server(
          TmuxPath.executable(),
          fn server, target ->
            {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", "echo mine; exit 3"])
            assert {:ok, %{exit: {:status, 3}}} = await(program)
            replace_from_hook(server, target, program.pane, [])
            wait_for_screen(server, program.pane, "again", Deadline.new(10_000))
            keep_origin(server, program.pane)
            replace_from_hook(server, target, program.pane, ["-E"])
            state = ~S(#{pane_dead_status}:#{pane_dead_signal}:#{@libtmux_program_generation})
            expected = "#{ended}:#{program.generation}"
            wait_for_format(server, program.pane, state, expected, Deadline.new(10_000))

            assert {:error, %{kind: :program_pane_unavailable}} = Program.screen(program, 10_000)

            assert {:error, %{details: %{pane_cleanup: :replaced}}} =
                     Program.close(program, 10_000)

            refute_slot(program)
            assert program.pane.id in pane_ids(server)
          end,
          native_helper: slow_start_helper(hangup)
        )
      end
    end

    @tag skip: if(@keeps_terminal, do: false, else: "requires tmux 3.8")
    test "a launcher that lost its supervisor and then its terminal shows the lost pane" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
        supervisor = supervisor(program)
        assert {_, 0} = System.cmd("kill", ["-STOP", supervisor])
        replace_from_hook(server, target, program.pane, ["-E"])
        assert {_, 0} = System.cmd("kill", ["-KILL", supervisor])
        wait_for_held_pane(server, program, "1:121", Deadline.new(10_000))

        assert {:error, %{kind: :program_result_unproved, details: details}} =
                 Program.close(program, 10_000)

        assert details == %{cleanup: :retired, pane_cleanup: :replaced}
        refute_slot(program)
        assert program.pane.id in pane_ids(server)
      end)
    end

    # The user's hook replaces the pane right after setup stored the mark, and
    # the library's own hook waits.
    test "a pane replaced during setup does not become the program's" do
      with_program_server(fn server, target ->
        sentinel = Path.join(Path.dirname(server.socket), "should-not-exec")
        marked = ~S(#{==:#{hook_argument_0},@libtmux_program_generation})
        respawn = "respawn-pane -k 'echo theirs; exit 122'"
        hook = Command.render(Command.new("if-shell", ["-F", marked, respawn]))

        with_held_hooks(server, target, fn ->
          tmux!(server, "set-option", ["-g", "remain-on-exit", "on"])
          tmux!(server, "set-hook", ["-g", "after-set-option", hook])
          {:ok, program} = Program.start(server, target, ["/usr/bin/touch", sentinel])
          tmux!(server, "set-hook", ["-gu", "after-set-option"])
          wait_for_held_pane(server, program, "1:122", Deadline.new(10_000))

          assert {:ok, %{exit: {:signal, 9}}} = Program.await(program, 10_000)
          refute File.exists?(sentinel)
          assert {:error, %{kind: :program_pane_unavailable}} = Program.screen(program, 10_000)
          assert {:error, %{details: %{pane_cleanup: :replaced}}} = Program.close(program, 10_000)
          assert Pane.capture!(server, program.pane) =~ "theirs"
        end)
      end)
    end

    test "a pane replaced right after the capture lends nothing to the program's screen" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", "echo mine; exit 3"])
        assert {:ok, %{screen: "mine\n" <> _}} = await(program)
        respawn = "respawn-pane -k -t #{program.pane.id} 'echo theirs; exec cat'"
        tmux!(server, "set-hook", ["-g", "after-capture-pane", respawn])
        assert {:error, %{kind: :program_pane_unavailable}} = Program.screen(program, 10_000)
        tmux!(server, "set-hook", ["-gu", "after-capture-pane"])
        assert {:error, %{details: %{pane_cleanup: :replaced}}} = Program.close(program, 10_000)
      end)
    end

    # tmux can see the closed terminal before it reaps the launcher.
    test "a launcher that is slow to exit still gives the program's screen" do
      helper = slow_exit_helper()

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          argv = ["/bin/sh", "-c", "echo mine; exit 3"]
          {:ok, program} = Program.start(server, target, argv)

          # tmux prints no process ID once it has closed its side of the terminal.
          wait_for_format(server, program.pane, ~S(#{pane_pid}), "", Deadline.new(10_000))
          assert {:ok, %{screen: "mine\n" <> _}} = Program.screen(program, 10_000)
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
          {:ok, program} = Program.start(server, target, argv)

          assert {:ok, %{exit: {:status, 3}, screen: "mine\n" <> _}} =
                   Program.await(program, 10_000)

          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
        end,
        native_helper: helper
      )
    end

    test "losing the launcher and its supervisor frees the slot and keeps the exit unknown" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
        supervisor = supervisor(program)
        # Stopped first, so that it cannot report the lost launcher.
        assert {_, 0} = System.cmd("kill", ["-STOP", supervisor])
        assert {_, 0} = System.cmd("kill", ["-KILL", "#{program.launcher}", supervisor])

        assert {:error, %{kind: :program_result_unproved, details: details}} =
                 Program.close(program, 10_000)

        assert details == %{reason: {:unknown_cleanup, :closed}, pane_cleanup: :removed}
        refute_slot(program)
        assert pane_ids(server) == [target.id]
      end)
    end

    test "closing after the tmux server died frees the slot" do
      for state <- [:running, :exited] do
        with_program_server(fn server, target ->
          argv = if state == :running, do: ["/bin/sleep", "60"], else: ["/bin/sh", "-c", "exit 3"]
          {:ok, program} = Program.start(server, target, argv)
          if state == :exited, do: assert({:ok, %{exit: {:status, 3}}} = await(program))
          {lease, _ticket} = program.lease
          daemon = Processes.identity!(program.daemon_witness.pid)
          assert {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(elem(daemon, 0))])
          assert :ok = Processes.await_exit([daemon], 5_000)

          case {state, Program.close(program, 10_000)} do
            {:exited, {:ok, result}} ->
              assert %{exit: {:status, 3}, pane_cleanup: :removed} = result
              assert {:error, %{kind: :stale_server}} = result.screen

            # The launcher reports the exit unless it is killed with the server.
            {:running, {:ok, result}} ->
              assert %{exit: {:signal, _}, pane_cleanup: :removed} = result

            {:running, {:error, error}} ->
              assert %{kind: :program_result_unproved, details: %{pane_cleanup: :removed}} = error
          end

          refute Process.alive?(lease)
        end)
      end
    end

    test "a program that signals its own process group ends as in a plain pane" do
      with_program_server(fn server, target ->
        for {source, exit} <- [
              {"trap 'kill 0' EXIT; exit 9", {:signal, 15}},
              {"trap : TERM; kill 0; exit 4", {:status, 4}},
              {"kill -KILL 0", {:signal, 9}},
              {"kill -STOP $$; exit 5", {:status, 5}}
            ] do
          argv = [
            "/bin/sh",
            "-c",
            "/usr/bin/setsid /bin/sleep 60 & echo ready:$!; read x; " <> source
          ]

          {:ok, program} = Program.start(server, target, argv)
          descendant = wait_for_pid(server, program.pane, Deadline.new(10_000))
          tree = Enum.map([program.launcher, program.pid, descendant], &Processes.identity!/1)
          assert :ok = Program.send_keys(program, ["Enter"])

          assert {:ok, %{exit: ^exit, cleanup: :retired}} = Program.await(program, 10_000)
          assert :ok = Processes.await_exit(tree, 2_000)
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
        end
      end)
    end

    # timeout gives its command the terminal only if it leads its own group.
    test "a program owns the terminal it reads and the keys typed into it" do
      with_program_server(fn server, target ->
        read = ["/bin/sh", "-c", "trap 'exit 6' CONT; echo ready; read x; exit 3"]

        for {argv, keys, exit} <- [
              {["/usr/bin/timeout", "30" | read], ["Enter"], {:status, 3}},
              {read, ["C-z", "Enter"], {:status, 3}},
              {["/bin/sleep", "60"], ["C-c"], {:signal, 2}}
            ] do
          {:ok, program} = Program.start(server, target, argv)

          if "Enter" in keys,
            do: wait_for_screen(server, program.pane, "ready", Deadline.new(10_000))

          assert :ok = Program.send_keys(program, keys)
          assert {:ok, %{exit: ^exit}} = Program.await(program, 10_000)
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
        end
      end)
    end

    # tmux leaves SIGTTOU ignored in its panes. Its default would stop a process
    # that takes the terminal from the background.
    test "a launcher with the default SIGTTOU gives the program the terminal" do
      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          argv = ["/usr/bin/timeout", "30", "/bin/sh", "-c", "read x; exit 3"]
          {:ok, program} = Program.start(server, target, argv)
          assert :ok = Program.send_keys(program, ["Enter"])
          assert {:ok, %{exit: {:status, 3}}} = Program.await(program, 10_000)
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
        end,
        native_helper: default_sigttou_helper()
      )
    end

    test "a program that kills its parent at once still starts and retires cleanly" do
      helper =
        patched_helper(
          ~S[(void)dprintf(fd, "S %ld\n", (long)child);],
          ~S[(void)poll(NULL, 0, 150); (void)dprintf(fd, "S %ld\n", (long)child);]
        )

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          for _ <- 1..5 do
            assert {:ok, program} =
                     Program.start(server, target, ["/bin/sh", "-c", "kill -9 $PPID; sleep 1"],
                       timeout: 15_000
                     )

            assert {:error, %{kind: :program_result_unproved, details: %{cleanup: :retired}}} =
                     Program.await(program, 8_000)

            assert {:error, %{kind: :program_result_unproved, details: details}} =
                     Program.close(program, 8_000)

            assert %{cleanup: :retired, pane_cleanup: :removed} = details
          end

          assert [] = Task.Supervisor.children(LibTmux.Program.Supervisor)
          assert pane_ids(server) == [target.id]
        end,
        native_helper: helper
      )
    end

    test "start returns only after the child leads the foreground process group" do
      helper =
        patched_helper(
          "if (setpgid(0, 0) == -1) goto failed;",
          "(void)poll(NULL, 0, 250); if (setpgid(0, 0) == -1) goto failed;"
        )

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"], timeout: 5_000)
          {_state, pgrp, tpgid} = proc_stat(program.pid)
          assert pgrp == program.pid
          assert tpgid == program.pid

          assert {:ok, %{exit: {:signal, 15}, pane_cleanup: :removed}} =
                   Program.close(program, 5_000)
        end,
        native_helper: helper
      )
    end

    test "supervisor aborts waiting when the owner leaves before the child reports" do
      root = TmuxPath.private_directory(System.tmp_dir!(), "program-report-abort")
      on_exit(fn -> File.rm_rf!(root) end)
      child_pid_file = Path.join(root, "child.pid")

      helper =
        patched_helper(
          "if (setpgid(0, 0) == -1) goto failed;",
          """
          {
              FILE *pf = fopen(#{inspect(child_pid_file)}, "w");
              if (pf) { fprintf(pf, "%ld\\n", (long)getpid()); fclose(pf); }
          }
          (void)poll(NULL, 0, 8000);
          if (setpgid(0, 0) == -1) goto failed;
          """
        )

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          started = System.monotonic_time(:millisecond)

          assert {:error, _} =
                   Program.start(server, target, ["/bin/sleep", "60"], timeout: 500)

          elapsed = System.monotonic_time(:millisecond) - started
          assert elapsed < 3_000
          assert pane_ids(server) == [target.id]

          wait_for_file(child_pid_file, Deadline.new(1_000))
          child_pid = child_pid_file |> File.read!() |> String.trim() |> String.to_integer()

          if File.exists?("/proc/#{child_pid}/stat") do
            identity = Processes.identity!(child_pid)

            try do
              assert :ok = Processes.await_exit([identity], 1_500)
            after
              if Processes.alive?(identity), do: System.cmd("kill", ["-KILL", "#{child_pid}"])
            end
          end
        end,
        native_helper: helper
      )
    end

    test "supervisor resumes the whole process group after SIGSTOP" do
      with_program_server(fn server, target ->
        marker = Path.join(Path.dirname(server.socket), "group-resumed")

        source =
          ~S"""
          (sleep 0.2; printf ok > "$1") &
          child=$!
          kill -STOP 0
          wait "$child"
          exit 5
          """

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source, "sh", marker])
        assert {:ok, %{exit: {:status, 5}}} = Program.await(program, 5_000)
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 5_000)
        assert File.read!(marker) == "ok"
      end)
    end

    # tmux keeps the pane alive until the command of pipe-pane has read all.
    test "closing waits for a pipe of the user and never cuts it" do
      with_program_server(fn server, target ->
        root = TmuxPath.private_directory(System.tmp_dir!(), "program-pipe")
        on_exit(fn -> File.rm_rf!(root) end)
        [gate, log] = Enum.map(["gate", "log"], &Path.join(root, &1))
        assert {_, 0} = System.cmd("mkfifo", [gate])

        {:ok, program} =
          Program.start(server, target, ["/bin/sh", "-c", "read x; seq 1 20000; exit 7"])

        pipe = "cat #{gate}; cat > #{log}.part; mv #{log}.part #{log}"
        tmux!(server, "pipe-pane", ["-t", program.pane.id, pipe])
        launcher = Processes.identity!(program.launcher)
        assert :ok = Program.send_keys(program, ["Enter"])
        assert :ok = Processes.await_exit([launcher], 10_000)

        assert {:error, %{details: %{handle: ^program, application: %{exit: {:status, 7}}}}} =
                 Program.close(program, 1_000)

        assert program.pane.id in pane_ids(server)
        File.write!(gate, "")

        assert {:ok, %{exit: {:status, 7}, pane_cleanup: :removed}} =
                 Program.close(program, 10_000)

        wait_for_file(log, Deadline.new(10_000))
        rows = log |> File.read!() |> String.split(~r/\r?\n/, trim: true)
        assert List.last(rows) == "20000"
        assert length(rows) >= 20_000
      end)
    end

    test "a pane that runs another command is refused before any hook has run" do
      with_program_server(fn server, target ->
        for state <- [:running, :exited] do
          source = if state == :running, do: "echo mine; exec sleep 60", else: "echo mine; exit 3"
          {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
          if state == :exited, do: assert({:ok, %{exit: {:status, 3}}} = await(program))

          with_held_hooks(server, target, fn ->
            respawn = ["-k", "-t", program.pane.id, "echo theirs; exit 122"]
            tmux!(server, "respawn-pane", respawn)
            wait_for_held_pane(server, program, "1:122", Deadline.new(10_000))

            assert {:error, %{kind: :program_pane_unavailable}} = Program.screen(program, 10_000)
            assert {:ok, %{exit: exit, screen: {:error, error}}} = Program.await(program, 10_000)
            assert error.kind == :program_pane_unavailable

            case state do
              :running -> assert {:signal, _} = exit
              :exited -> assert exit == {:status, 3}
            end

            assert {:error, %{details: %{pane_cleanup: :replaced}}} =
                     Program.close(program, 10_000)

            assert {:ok, %{value: screen}} = Pane.capture(server, program.pane)
            assert screen =~ "theirs"
          end)

          tmux!(server, "kill-pane", ["-t", program.pane.id])
        end
      end)
    end

    @tag skip: if(@drops_terminal, do: false, else: "requires tmux 3.8a or newer")
    test "an emptied pane is refused before any hook has run" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])

        with_held_hooks(server, target, fn ->
          replace_pane(server, program.pane, ["-E"])
          wait_for_held_pane(server, program, "0:", Deadline.new(10_000))
          assert {:ok, %{exit: {:signal, _}}} = Program.await(program, 10_000)
          assert {:error, %{details: %{pane_cleanup: :replaced}}} = Program.close(program, 10_000)
          assert program.pane.id in pane_ids(server)
        end)
      end)
    end

    # The hook replaces the pane right after the command that prints a receipt.
    test "a hook of the user cannot replace the pane between the check and the action" do
      with_program_server(fn server, target ->
        bare = ~S(#{==:#{hook_argument_0},libtmux-program })
        counters = ~S(#{m:*history_size*,#{hook_argument_0}})

        for {action, receipt} <- [input: bare, screen: counters, close: bare] do
          argv =
            if action == :input, do: ["/bin/cat"], else: ["/bin/sh", "-c", "echo mine; exit 3"]

          {:ok, program} = Program.start(server, target, argv)
          if action != :input, do: assert({:ok, _} = await(program))
          id = program.pane.id
          theirs = "respawn-pane -k -t #{id} 'echo theirs; exec cat' ; set-option -g @replaced 1"
          hook = Command.render(Command.new("if-shell", ["-F", receipt, theirs]))
          tmux!(server, "set-option", ["-g", "@replaced", "0"])
          tmux!(server, "set-hook", ["-g", "after-display-message", hook])

          case action do
            :input -> assert :ok = Program.send_text(program, "secret\n")
            :screen -> assert {:ok, %{screen: "mine\n" <> _}} = Program.screen(program, 10_000)
            :close -> assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
          end

          tmux!(server, "set-hook", ["-gu", "after-display-message"])
          replaced = tmux!(server, "show-options", ["-gv", "@replaced"])

          if action == :close do
            assert replaced == "0\n"
            refute id in pane_ids(server)
          else
            assert replaced == "1\n"
            tmux!(server, "send-keys", ["-t", id, "typed by them", "Enter"])

            refute wait_for_screen(server, program.pane, "typed by them", Deadline.new(10_000)) =~
                     "secret"

            assert {:error, %{details: %{pane_cleanup: :replaced}}} =
                     Program.close(program, 10_000)

            tmux!(server, "kill-pane", ["-t", id])
          end
        end
      end)
    end

    test "arguments that read as a tmux format do not hide the program's pane" do
      with_program_server(fn server, target ->
        for argument <- ["\#{pane_id}", "\#{", "\#,}", "},a", "%H %%", "\#(exit 1)"] do
          argv = ["/bin/sh", "-c", ~S(printf %s "$1"; exit 7), "sh", argument]

          assert {:ok, %{exit: {:status, 7}, screen: screen, pane_cleanup: :removed}} =
                   Program.run(server, target, argv)

          assert String.trim(screen) == argument
        end
      end)
    end

    test "closing removes only the program's pane after a hook moves others beside it" do
      with_program_server(fn server, target ->
        tmux!(server, "new-session", ["-d", "-s", "keep", "sleep 60"])
        tmux!(server, "split-window", ["-d", "-t", "keep:", "sleep 60"])
        theirs = pane_ids(server)

        for hook <- ["join-pane -d -s keep:0.1", "swap-pane -d -s keep:0.0"] do
          tmux!(server, "set-hook", ["-g", "after-split-window", hook])
          {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
          assert pane_ids(server) == Enum.sort([program.pane.id | theirs])
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
          assert pane_ids(server) == theirs
        end
      end)
    end

    test "replacing the pane ends a program that ignores the hangup" do
      with_program_server(fn server, target ->
        source =
          ~S(trap '' HUP INT TERM; /usr/bin/setsid /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)

        for flags <- [[], ["-E"]] do
          {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
          descendant = wait_for_pid(server, program.pane, Deadline.new(10_000))
          tree = Enum.map([program.launcher, program.pid, descendant], &Processes.identity!/1)
          replace_pane(server, program.pane, flags)

          assert {:ok, %{exit: {:signal, 9}, cleanup: :retired}} = Program.await(program, 10_000)
          assert :ok = Processes.await_exit(tree, 2_000)
          assert {:error, %{details: %{pane_cleanup: :replaced}}} = Program.close(program, 10_000)
        end
      end)
    end

    test "losing the native pane launcher retires a resistant worker and descendant" do
      with_program_server(fn server, target ->
        source = ~S(trap '' HUP INT TERM; /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)
        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        launcher = Processes.identity!(program.launcher)
        child = Processes.identity!(program.pid)
        descendant = wait_for_pid(server, program.pane, Deadline.new(2_000))
        tree = [child, Processes.identity!(descendant)]

        try do
          assert Processes.alive?(launcher)
          assert {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(program.launcher)])

          assert {:ok, %{exit: {:signal, 9}, cleanup: :retired}} = await(program)
          assert :ok = Processes.await_exit([launcher | tree], 2_000)
        after
          for {pid, _} = identity <- tree, Processes.alive?(identity) do
            System.cmd("kill", ["-KILL", Integer.to_string(pid)])
          end
        end
      end)
    end

    test "losing the owner retires the old process tree while a sibling stays live" do
      with_program_server(fn server, target ->
        source =
          ~S(trap '' HUP INT TERM; /usr/bin/setsid /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        {:ok, sibling} = Program.start(server, target, ["/bin/cat"])
        descendant = wait_for_pid(server, program.pane, Deadline.new(2_000))
        tree = Enum.map([program.launcher, program.pid, descendant], &Processes.identity!/1)
        sibling_pid = Processes.identity!(sibling.pid)

        owner = program.owner
        assert 1 = :erlang.trace(owner, true, [:receive])
        %Task{pid: waiter_pid} = waiter = Task.async(fn -> await(program) end)
        assert_receive {:trace, ^owner, :receive, {:"$gen_call", {^waiter_pid, _}, _}}, 2_000

        monitor = Process.monitor(owner)
        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}

        assert {:error, %{kind: :program_result_unproved, certainty: :unknown}} =
                 Task.await(waiter)

        assert {:error, %{kind: :program_result_unproved, certainty: :unknown}} = await(program)
        assert :ok = Processes.await_exit(tree, 2_000)
        assert Processes.alive?(sibling_pid)
        assert {:ok, %{cleanup: :retired, pane_cleanup: :removed}} = Program.close(sibling, 2_000)
      end)
    end

    test "losing the supervisor proves retirement independently from its missing exit status" do
      with_program_server(fn server, target ->
        source =
          ~S(trap '' HUP INT TERM; /usr/bin/setsid /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        descendant = wait_for_pid(server, program.pane, Deadline.new(2_000))

        native_parent = supervisor(program)
        supervisor = String.to_integer(native_parent)
        ids = [program.pid, supervisor, descendant, program.launcher]
        tree = Enum.map(ids, &Processes.identity!/1)

        try do
          assert {_, 0} = System.cmd("kill", ["-KILL", native_parent])

          assert {:error, %{kind: :program_result_unproved, details: %{cleanup: :retired}}} =
                   await(program)

          assert :ok = Processes.await_exit(tree, 2_000)

          assert {:error, %{kind: :program_result_unproved, details: %{pane_cleanup: :removed}}} =
                   Program.close(program, 2_000)

          assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
          assert pane.id == target.id
        after
          for {pid, _} = identity <- tree, Processes.alive?(identity) do
            System.cmd("kill", ["-KILL", Integer.to_string(pid)])
          end
        end
      end)
    end

    test "reports the qualified daemon and every required primitive before creating a pane" do
      with_program_server(fn server, target ->
        directory = Path.dirname(server.socket)
        entries = File.ls!(directory)

        assert {:ok, report} = Program.capabilities(server, target)
        {"tmux " <> version, 0} = System.cmd(TmuxPath.executable(), ["-V"])
        assert report.daemon_version == String.trim(version)
        assert report.server_instance == target.server_instance
        assert length(Program.required_primitives()) == 8
        assert {:ok, %{name: "if-shell"}} = LibTmux.Capabilities.command(report, "if-shell")

        for id <- Program.required_primitives() do
          assert {:ok, %{supported: true}} = LibTmux.Capabilities.require(report, id)
        end

        expired = %{target | server_instance: "expired"}

        assert {:error, %{kind: :stale_target, certainty: :no_write}} =
                 Program.start(server, expired, ["/usr/bin/true"])

        assert {:error, %{kind: :invalid_program_directory, certainty: :no_write}} =
                 Program.start(server, target, ["/usr/bin/true"], cwd: "./relative")

        assert {:error, %{kind: :invalid_program_environment, certainty: :no_write}} =
                 Program.start(server, target, ["/usr/bin/true"], env: %{"BAD=KEY" => "x"})

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
        assert File.ls!(directory) == entries
      end)
    end

    test "a program sends only the commands and flags its claim publishes" do
      {executable, log} = recording_tmux()

      with_program_server(executable, fn server, target ->
        File.write!(log, "")
        assert {:ok, _report} = Program.capabilities(server, target)
        options = [axis: :horizontal, size: {:cells, 20}]

        assert {:ok, %{exit: {:status, 7}, pane_cleanup: :removed}} =
                 Program.run(server, target, ["/bin/sh", "-c", "exit 7"], options)

        {:ok, program} = Program.start(server, target, ["/bin/cat"], size: {:percent, 30})
        assert :ok = Program.send_text(program, "pine")
        assert :ok = Program.send_keys(program, ["Enter"])
        assert {:ok, _screen} = Program.screen(program)
        assert {:ok, %{exit: {:signal, 15}}} = Program.cancel(program, 2_000)
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 2_000)

        sent = sent_commands(File.read!(log))

        claim =
          Enum.find(
            LibTmux.Capabilities.manifest()["capabilities"],
            &(&1["id"] == "program-owned")
          )

        published = Map.new(claim["commands"], &{&1["command"], &1["flags"]})

        assert Enum.sort(Map.keys(sent)) == Enum.sort(Map.keys(published))

        for {command, flags} <- sent do
          assert {command, flags -- published[command]} == {command, []}
        end

        assert "-h" in sent["split-window"] and "-l" in sent["split-window"]
      end)
    end

    test "a changed daemon start witness refuses before the split" do
      executable = tmux_with_wrong_start_witness()

      with_program_server(executable, fn server, target ->
        directory = Path.dirname(server.socket)
        marker = Path.join(directory, "application-started")

        assert {:ok, %{stdout: started}} =
                 Server.run(server, Command.new("display-message", ["-p", ~S"#{start_time}"]))

        assert String.to_integer(String.trim(started)) > 1

        assert {:error, %{kind: :program_pane_unavailable, phase: :split, certainty: :no_write}} =
                 Program.start(server, target, ["/usr/bin/touch", marker])

        refute File.exists?(marker)
        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
        assert File.ls!(directory) == ["tmux.sock"]
      end)
    end

    test "short-lived literal argv preserves empty and shell-significant arguments" do
      with_program_server(fn server, target ->
        {:ok, session_ref} = Ref.new(:session, "$0", target.server_instance)

        assert {:error, %{kind: :invalid_program_target, certainty: :no_write}} =
                 Program.start(server, session_ref, ["/usr/bin/true"])

        argv = ["/usr/bin/printf", "<%s><%s><%s>", "", "a;", ~S($HOME & 'b')]
        {:ok, program} = Program.start(server, target, argv)
        assert {:ok, %{exit: {:status, 0}, cleanup: :retired, screen: screen}} = await(program)
        assert screen =~ ~S(<><a;><$HOME & 'b'>)

        assert {:error, %{kind: :program_finished, phase: :input}} =
                 Program.send_text(program, "late")
      end)
    end

    test "a newline and bytes that are not UTF-8 reach the program unchanged" do
      with_program_server(fn server, target ->
        receipt = Path.join(Path.dirname(server.socket), "arguments")
        arguments = ["line one\nline two", <<0xFF, 0xFE, ?a>>, "tab\there"]
        source = ~S(out=$1; shift; printf '<%s>' "$@" > "$out")

        assert {:ok, %{exit: {:status, 0}}} =
                 Program.run(server, target, ["/bin/sh", "-c", source, "sh", receipt | arguments])

        assert File.read!(receipt) == "<line one\nline two><\xFF\xFEa><tab\there>"
        File.rm!(receipt)
      end)
    end

    test "a one-element argv reaches the program as one argument" do
      with_program_server(fn server, target ->
        program = Path.join(Path.dirname(server.socket), "one arg;")
        File.write!(program, ~s(#!/bin/sh\nprintf '<%s><%s>' "${0##*/}" "$#"\n))
        File.chmod!(program, 0o700)

        assert {:ok, %{exit: {:status, 0}, screen: screen}} =
                 Program.run(server, target, [program])

        assert screen =~ "<one arg;><0>"
        File.rm!(program)
      end)
    end

    test "an argv too large for one tmux command refuses before a split" do
      {executable, log} = recording_tmux()

      with_program_server(executable, fn server, target ->
        fits = ["/usr/bin/true", String.duplicate("x", 3_000)]
        assert {:ok, %{exit: {:status, 0}}} = Program.run(server, target, fits)

        # Each argv byte takes four in the split command, which tmux caps at 16,364.
        # Every size tried around the cap runs or refuses before the split.
        largest = largest_argv(server, target, 3_000, 4_100)
        assert largest >= 3_600

        for bytes <- [4_100, 8_000, 15_900] do
          File.write!(log, "")
          argv = ["/usr/bin/true", String.duplicate("x", bytes)]

          assert {:error, %{kind: :invalid_program_argv, certainty: :no_write} = error} =
                   Program.run(server, target, argv)

          assert error.phase == :validation
          refute Map.has_key?(sent_commands(File.read!(log)), "split-window")
        end

        assert pane_ids(server) == [target.id]
      end)
    end

    test "argv and environment past their limits refuse before a pane exists" do
      with_program_server(fn server, target ->
        entries = ["/usr/bin/true" | List.duplicate("x", 59)]

        for argv <- [entries, ["/usr/bin/true", <<0>>], ["relative"], []] do
          assert {:error, %{kind: :invalid_program_argv, certainty: :no_write}} =
                   Program.start(server, target, argv)
        end

        for env <- [
              Map.new(1..17, &{"K#{&1}", ""}),
              %{String.duplicate("K", 129) => ""},
              %{"K" => String.duplicate("v", 1_025)},
              %{"1K" => ""},
              %{"K" => <<0>>}
            ] do
          assert {:error, %{kind: :invalid_program_environment, certainty: :no_write}} =
                   Program.start(server, target, ["/usr/bin/true"], env: env)
        end

        assert {:ok, %{exit: {:status, 0}}} = Program.run(server, target, Enum.drop(entries, -1))
        assert pane_ids(server) == [target.id]
      end)
    end

    test "the final screen is joined rows of text without escape sequences" do
      with_program_server(fn server, target ->
        # The program stays until its output is on the screen, then exits 3.
        source = ~S"""
        /bin/stty -echo || exit 125
        printf '\033[31mred\033[0m \346\227\245 a\377b\n%0300d\nready' 7
        IFS= read -r _
        exit 3
        """

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        assert {:ok, _} = Pane.wait_for_text(server, program.pane, "ready", timeout: 2_000)
        assert {:ok, %{screen: current}} = Program.screen(program)
        assert :ok = Program.send_keys(program, ["Enter"])
        assert {:ok, %{exit: {:status, 3}, screen: screen}} = await(program)

        assert [first, wrapped, "ready" | blank] = String.split(screen, "\n")
        assert first == "red 日 a\uFFFDb"
        assert wrapped == String.duplicate("0", 299) <> "7"
        assert Enum.all?(blank, &(&1 == ""))
        refute screen =~ "\e"
        assert String.starts_with?(current, first <> "\n" <> wrapped <> "\nready")
      end)
    end

    test "screen capture handles VT sequences, Unicode, tabs, bare CR and trailing spaces" do
      with_program_server(fn server, target ->
        resize = Command.new("resize-window", ["-t", target.id, "-x", "80", "-y", "24"])
        assert {:ok, _} = Server.run(server, resize)

        source = ~S"""
        /bin/stty -echo || exit 125
        printf '\033]2;hidden-title\007\033P1$rhidden-dcs\033\\\033[1;32mok\033[0m '
        printf '\033]8;;https://example.com\007link\033]8;;\007\n'
        printf 'wide:\346\227\245\344\270\255 comb:e\314\201 bad:\377|\303x\n'
        printf 'abcd\rXY\n'
        printf 'a\tb\n'
        printf '123456789\rX\tZ\n'
        printf 'tail   \n'
        printf 'ready'
        IFS= read -r _
        exit 0
        """

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        assert {:ok, _} = Pane.wait_for_text(server, program.pane, "ready", timeout: 2_000)
        assert :ok = Program.send_keys(program, ["Enter"])
        assert {:ok, %{exit: {:status, 0}, screen: screen}} = await(program)

        assert String.ends_with?(screen, "\n")
        refute screen =~ "\e"
        refute screen =~ "hidden-title"
        refute screen =~ "hidden-dcs"
        refute screen =~ "example.com"

        assert [osc_line, unicode_line, cr_line, tab_empty, tab_over, tail_line, "ready" | blank] =
                 String.split(screen, "\n")

        assert osc_line == "ok link"
        assert unicode_line == "wide:日中 comb:e\u0301 bad:\uFFFD|\uFFFDx"
        assert cr_line == "XYcd"
        assert tab_empty == "a\tb"
        assert tab_over == "X2345678Z"
        assert tail_line == "tail   "
        assert Enum.all?(blank, &(&1 == ""))
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 2_000)
      end)
    end

    test "a screen above 65,536 bytes is an error beside the exit" do
      with_program_server(fn server, target ->
        resize = Command.new("resize-window", ["-t", target.id, "-x", "400", "-y", "400"])
        assert {:ok, _} = Server.run(server, resize)
        receipt = Path.join(Path.dirname(server.socket), "written")

        # 199 rows of 399 digits, then stay until the test has seen them written.
        source = ~S"""
        /bin/stty -echo || exit 125
        /usr/bin/seq -f '%0399.0f' 1 199
        : > "$1"
        IFS= read -r _
        exit 3
        """

        argv = ["/bin/sh", "-c", source, "screen", receipt]
        options = [axis: :horizontal, size: {:percent, 99}]
        {:ok, program} = Program.start(server, target, argv, options)
        wait_for_file(receipt, Deadline.new(5_000))

        assert {:error, %{kind: :resource_limit, phase: :capture}} = Program.screen(program)
        assert :ok = Program.send_keys(program, ["Enter"])

        assert {:ok, %{exit: {:status, 3}, screen: {:error, error}, history: :unavailable}} =
                 await(program)

        assert %{kind: :resource_limit, phase: :capture} = error
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 2_000)
      end)
    end

    test "environment overrides reach the program and no command line" do
      with_program_server(fn server, target ->
        receipt = Path.join(Path.dirname(server.socket), "witness")
        value = "s3cr3t $HOME ;\nsecond line"
        source = ~S(printf '%s' "$WITNESS" > "$1.part" && mv "$1.part" "$1" && exec /bin/cat)
        argv = ["/bin/sh", "-c", source, "witness", receipt]

        {:ok, program} = Program.start(server, target, argv, env: %{"WITNESS" => value})
        wait_for_file(receipt, Deadline.new(2_000))
        assert File.read!(receipt) == value

        # The launcher, its supervisor and the program are all listed here.
        leaked =
          for path <- Path.wildcard("/proc/[0-9]*/cmdline"),
              {:ok, line} <- [File.read(path)],
              line =~ "s3cr3t",
              do: path

        assert leaked == []
        assert File.read!("/proc/#{program.launcher}/cmdline") =~ "witness"

        started =
          Command.new("display-message", ["-p", "-t", program.pane.id, ~S"#{pane_start_command}"])

        assert {:ok, %{stdout: command}} = Server.run(server, started)
        assert command =~ "witness"
        refute command =~ "s3cr3t"

        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 2_000)
      end)
    end

    test "sixteen environment overrides of the largest size reach the program" do
      with_program_server(fn server, target ->
        env =
          Map.new(
            1..16,
            &{String.pad_trailing("K#{&1}_", 128, "k"), String.duplicate("v", 1_024)}
          )

        source = ~S"""
        test "$(/usr/bin/env | /bin/grep -c '^K[0-9]*_k*=v\{1024\}$')" = 16
        """

        assert {:ok, %{exit: {:status, 0}}} =
                 Program.run(server, target, ["/bin/sh", "-c", source], env: env)
      end)
    end

    test "reports normal exit 143, termination by SIGTERM and exec failure separately" do
      with_program_server(fn server, target ->
        {:ok, exited} = Program.start(server, target, ["/bin/sh", "-c", "printf final; exit 143"])
        assert {:ok, %{exit: {:status, 143}, screen: screen}} = await(exited)
        assert screen =~ "final"

        {:ok, signalled} = Program.start(server, target, ["/bin/sh", "-c", ~S(kill -TERM "$$")])
        assert {:ok, %{exit: {:signal, 15}, cleanup: :retired}} = await(signalled)

        missing = Path.join(Path.dirname(server.socket), "no-executable")
        {:ok, failed} = Program.start(server, target, [missing])
        assert {:ok, %{exit: {:launch_failed, 2}, cleanup: :retired}} = await(failed)
      end)
    end

    test "await joins concurrent observers without polling the owner" do
      with_program_server(fn server, target ->
        script = ~S"""
        printf 'waiting\n'
        IFS= read -r input || exit 1
        printf 'joined: %s\n' "$input"
        exit 23
        """

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", script])
        wait_for_screen(server, program.pane, "waiting", Deadline.new(2_000))

        owner = program.owner
        caller = self()
        assert 1 = :erlang.trace(owner, true, [:receive])

        try do
          monitors = Process.info(caller, :monitors)
          assert {:error, %{kind: :program_timeout, phase: :await}} = Program.await(program, 300)
          assert ^monitors = Process.info(caller, :monitors)

          assert_receive {:trace, ^owner, :receive, {:"$gen_call", {^caller, _}, _}}
          delivered = :erlang.trace_delivered(owner)
          assert_receive {:trace_delivered, ^owner, ^delivered}
          refute_receive {:trace, ^owner, :receive, {:"$gen_call", {^caller, _}, _}}, 0

          [left, right, abandoned] =
            for _ <- 1..3 do
              Task.async(fn -> Program.await(program, 5_000) end)
            end

          for %Task{pid: pid} <- [left, right, abandoned] do
            assert_receive {:trace, ^owner, :receive, {:"$gen_call", {^pid, _}, _}}, 2_000
          end

          assert nil == Task.shutdown(abandoned, :brutal_kill)
          assert :ok = Program.send_text(program, "accepted")
          assert :ok = Program.send_keys(program, ["Enter"])

          assert {:ok, %{exit: {:status, 23}, cleanup: :retired, screen: screen} = result} =
                   Task.await(left)

          assert screen =~ "joined: accepted"
          assert {:ok, ^result} = Task.await(right)
          assert {:ok, ^result} = Program.await(program, 3_000)

          assert {:ok, %{exit: {:status, 23}, pane_cleanup: :removed}} =
                   Program.close(program, 3_000)
        after
          if Process.alive?(owner), do: :erlang.trace(owner, false, [:receive])
        end
      end)
    end

    test "wait timeout leaves a FIFO reader alive, then cancel reaps only that worker" do
      with_program_server(fn server, target ->
        dir = Path.dirname(server.socket)
        path = Path.join(dir, "left; $file")
        fifo = Path.join(dir, "right")
        input = "file comparison"
        File.write!(path, input)
        {_, 0} = System.cmd("mkfifo", [fifo])

        {:ok, right} = Program.start(server, target, ["/usr/bin/sha256sum", "--", fifo])
        right_child = Processes.identity!(right.pid)
        right_launcher = Processes.identity!(right.launcher)

        {:ok, left} = Program.start(server, target, ["/usr/bin/sha256sum", "--", path])
        assert {:ok, %{exit: {:status, 0}, cleanup: :retired, screen: screen}} = await(left)
        assert screen =~ Base.encode16(:crypto.hash(:sha256, input), case: :lower)

        assert {:error, %{kind: :program_timeout, phase: :await}} = Program.await(right, 25)
        assert :ok = :sys.suspend(right.owner)

        try do
          assert {:error, %{kind: :program_timeout, phase: :cancel}} = Program.cancel(right, 25)
        after
          :sys.resume(right.owner)
        end

        assert {:error, %{kind: :program_timeout, phase: :await}} = Program.await(right, 25)
        assert Processes.alive?(right_child)

        assert {:ok, %{exit: {:signal, 15}, cleanup: :retired, screen: right_screen}} =
                 Program.cancel(right, 3_000)

        assert is_binary(right_screen)
        assert :ok = Processes.await_exit([right_child, right_launcher])
        assert {:ok, %{exit: {:status, 0}, screen: ^screen}} = await(left)
      end)
    end

    test "interactive sibling survives cancellation of a resistant application tree" do
      with_program_server(fn server, target ->
        source = ~S(IFS= read -r line; printf 'received=<%s>' "$line")
        {:ok, reader} = Program.start(server, target, ["/bin/sh", "-c", source])
        reader_ids = Enum.map([reader.pid, reader.launcher], &Processes.identity!/1)

        source = ~S(trap '' INT TERM; /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)
        {:ok, resistant} = Program.start(server, target, ["/bin/sh", "-c", source])
        resistant_ids = Enum.map([resistant.pid, resistant.launcher], &Processes.identity!/1)
        descendant = wait_for_pid(server, resistant.pane, Deadline.new(2_000))
        descendant_id = Processes.identity!(descendant)

        assert :ok = Program.send_keys(resistant, ["C-c"])
        assert {:error, %{kind: :program_timeout}} = Program.await(resistant, 50)
        assert {:error, %{kind: :program_timeout}} = Program.await(reader, 25)
        assert Processes.alive?(descendant_id)

        assert {:ok, %{exit: {:signal, 9}, cleanup: :retired, screen: screen}} =
                 Program.cancel(resistant, 3_000)

        assert screen =~ "ready:"
        assert :ok = Processes.await_exit([descendant_id | resistant_ids])
        assert Enum.all?(reader_ids, &Processes.alive?/1)

        assert :ok = Program.send_text(reader, ~S(a; $HOME))
        assert :ok = Program.send_keys(reader, ["Enter"])
        assert {:ok, %{exit: {:status, 0}, screen: screen}} = await(reader)
        assert screen =~ ~S(received=<a; $HOME>)
        assert :ok = Processes.await_exit(reader_ids)
      end)
    end

    test "closing the creating process retires its active launcher and child" do
      with_program_server(fn server, target ->
        parent = self()

        {caller, monitor} =
          spawn_monitor(fn ->
            {:ok, program} = Program.start(server, target, ["/bin/cat"])
            ids = Enum.map([program.pid, program.launcher], &Processes.identity!/1)
            send(parent, {:started, ids})

            receive do
              :leave -> :ok
            end
          end)

        assert_receive {:started, identities}, 2_000
        send(caller, :leave)
        assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}
        assert :ok = Processes.await_exit(identities)
      end)
    end

    test "post-split failure keeps the cause and removes the retained pane before release" do
      executable = faulting_tmux()

      with_program_server(executable, fn server, target ->
        marker = Path.join(Path.dirname(server.socket), "application-started")

        assert {:error,
                %{
                  kind: :command_error,
                  phase: :command,
                  details: %{
                    program_phase: :retain_screen,
                    pane_id: "%1",
                    exit_status: 7,
                    cleanup: :pane_removed
                  }
                }} = Program.start(server, target, ["/usr/bin/touch", marker])

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
        refute File.exists?(marker)
        assert File.ls!(Path.dirname(server.socket)) == ["tmux.sock"]
      end)
    end

    test "owning startup expiry gets a separate budget to remove its accepted pane" do
      {executable, _fault, _setup} = slow_setup_tmux()

      with_program_server(executable, fn server, target ->
        receipt = Path.join(Path.dirname(server.socket), "application-started")

        assert {:error, %{kind: :timeout, details: %{pane_id: "%1", cleanup: :pane_removed}}} =
                 Program.run(server, target, ["/usr/bin/touch", receipt],
                   timeout: 600,
                   cleanup_timeout: 2_000
                 )

        refute File.exists?(receipt)
        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "a launcher that runs again during startup finds no listener" do
      {executable, _fault, setup} = slow_setup_tmux()

      with_program_server(executable, fn server, target ->
        start =
          Task.async(fn -> Program.run(server, target, ["/usr/bin/true"], timeout: 20_000) end)

        wait_for_file(setup, Deadline.new(10_000))
        directory = Path.dirname(server.socket)
        assert [name] = File.ls!(directory) -- ["tmux.sock"]
        address = {:local, Path.join(directory, name)}
        assert {:error, :econnrefused} = :gen_tcp.connect(address, 0, [:binary], 1_000)
        assert {:ok, %{exit: {:status, 0}}} = Task.await(start, 30_000)
      end)
    end

    test "unproved startup cleanup retains an exact retry handle" do
      {executable, fault, _setup} = slow_setup_tmux()
      File.touch!(fault)

      with_program_server(executable, fn server, target ->
        receipt = Path.join(Path.dirname(server.socket), "application-started")

        assert {:error,
                %{
                  kind: :timeout,
                  details: %{cleanup: {:pane_removal_unproved, _}, handle: pending}
                }} =
                 Program.start(server, target, ["/usr/bin/touch", receipt], timeout: 600)

        refute File.exists?(receipt)
        File.rm!(fault)

        assert {:ok, %{pane_cleanup: :removed, application: :unproved}} =
                 Program.close(pending, 2_000)

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "creator death before split removes the listener while the daemon stays alive" do
      {executable, receipt} = blocked_split_tmux()

      with_program_server(executable, fn server, target ->
        marker = Path.join(Path.dirname(server.socket), "application-started")

        {caller, monitor} =
          spawn_monitor(fn -> Program.start(server, target, ["/usr/bin/touch", marker]) end)

        try do
          wait_for_file(receipt, Deadline.new(2_000))
          assert [listener] = Path.wildcard(Path.join(Path.dirname(server.socket), "p-*"))
          Process.exit(caller, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
          wait_for_absence(listener, Deadline.new(2_000))

          refute File.exists?(marker)
          assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
          assert pane.id == target.id
        after
          if Process.alive?(caller), do: Process.exit(caller, :kill)
        end
      end)
    end

    test "creator death after the split receipt removes the waiting launcher's pane" do
      {executable, _fault, setup} = slow_setup_tmux()

      with_program_server(executable, fn server, target ->
        marker = Path.join(Path.dirname(server.socket), "application-started")

        {creator, monitor} =
          spawn_monitor(fn -> Program.start(server, target, ["/usr/bin/touch", marker]) end)

        try do
          wait_for_file(setup, Deadline.new(2_000))
          assert [listener] = Path.wildcard(Path.join(Path.dirname(server.socket), "p-*"))
          assert {:ok, %{pid: pid}} = server |> Server.snapshot!() |> Snapshot.fetch(:pane, "%1")
          launcher = Processes.identity!(pid)

          Process.exit(creator, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^creator, :killed}
          wait_for_absence(listener, Deadline.new(2_000))
          wait_for_panes(server, [target.id], Deadline.new(2_000))
          assert :ok = Processes.await_exit([launcher], 2_000)
          refute File.exists?(marker)
        after
          if Process.alive?(creator), do: Process.exit(creator, :kill)
        end
      end)
    end

    test "creator death keeps cleanup responsibility for a pending startup handle" do
      {executable, fault, _setup} = slow_setup_tmux()
      File.touch!(fault)
      test = self()

      with_program_server(executable, fn server, target ->
        {creator, monitor} =
          spawn_monitor(fn ->
            result = Program.start(server, target, ["/bin/true"], timeout: 600)
            send(test, {self(), result})
            wait_for_test()
          end)

        try do
          assert_receive {^creator, {:error, %{details: %{handle: pending}}}}, 3_000
          assert {:ok, _} = server |> Server.snapshot!() |> Snapshot.fetch(:pane, pending.pane.id)
          File.rm!(fault)
          Process.exit(creator, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^creator, :killed}
          wait_for_panes(server, [target.id], Deadline.new(2_000))
        after
          if Process.alive?(creator), do: Process.exit(creator, :kill)
        end
      end)
    end

    test "creator death retires an active detached process tree and leaves a sibling" do
      source =
        ~S(trap '' HUP INT TERM; /usr/bin/setsid /bin/sleep 120 & printf 'ready:%s\n' "$!"; wait)

      test = self()

      with_program_server(fn server, target ->
        {:ok, sibling} = Program.start(server, target, ["/bin/cat"])
        sibling_identity = Processes.identity!(sibling.pid)

        {creator, monitor} =
          spawn_monitor(fn ->
            send(test, {self(), Program.start(server, target, ["/bin/sh", "-c", source])})
            wait_for_test()
          end)

        try do
          assert_receive {^creator, {:ok, program}}, 2_000
          descendant = wait_for_pid(server, program.pane, Deadline.new(2_000))
          tree = Enum.map([program.launcher, program.pid, descendant], &Processes.identity!/1)
          Process.exit(creator, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^creator, :killed}

          assert :ok = Processes.await_exit(tree, 2_000)
          wait_for_panes(server, [target.id, sibling.pane.id], Deadline.new(2_000))
          assert Processes.alive?(sibling_identity)
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(sibling, 2_000)
        after
          if Process.alive?(creator), do: Process.exit(creator, :kill)
        end
      end)
    end

    test "active and retained programs keep bounded admission slots until close" do
      with_program_server(fn server, target ->
        assert {:ok, active} =
                 Program.start(server, target, ["/bin/cat"], axis: :horizontal, size: {:cells, 1})

        programs =
          for _ <- 1..15 do
            assert {:ok, handle} =
                     Program.start(server, target, ["/bin/true"],
                       axis: :horizontal,
                       size: {:cells, 1}
                     )

            assert {:ok, %{exit: {:status, 0}}} = await(handle)
            handle
          end

        before = Server.snapshot!(server)

        assert {:error, %{kind: :program_capacity, certainty: :no_write}} =
                 Program.start(server, target, ["/bin/true"])

        assert before.panes == Server.snapshot!(server).panes

        assert {:ok, %{exit: {:signal, 15}, pane_cleanup: :removed}} =
                 Program.close(active, 2_000)

        refute Process.alive?(active.owner)
        assert {:ok, next} = Program.start(server, target, ["/bin/true"])
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(next, 2_000)

        for handle <- programs do
          assert {:ok, %{pane_cleanup: :removed}} = Program.close(handle, 2_000)
        end
      end)
    end

    test "an expired admission cannot split after the supervisor resumes" do
      with_program_server(fn server, target ->
        supervisor = Process.whereis(LibTmux.Program.Supervisor)
        directory = Path.dirname(server.socket)
        marker = Path.join(directory, "application-started")
        :ok = :sys.suspend(supervisor)

        attempt =
          Task.async(fn ->
            Program.start(server, target, ["/usr/bin/touch", marker], timeout: 100)
          end)

        outcome =
          try do
            Task.yield(attempt, 800)
          after
            :ok = :sys.resume(supervisor)
          end

        assert {:ok, {:error, %{kind: :program_timeout, certainty: :no_write}}} = outcome
        assert is_list(Task.Supervisor.children(supervisor))
        assert File.ls!(directory) == ["tmux.sock"]
        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
        assert {:ok, %{exit: {:status, 0}}} = Program.run(server, target, ["/bin/true"])
        refute File.exists?(marker)
      end)
    end

    test "a deadline during the cancellation leaves the handle in the error" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/sleep", "60"])
        supervisor = supervisor(program)
        assert {_, 0} = System.cmd("kill", ["-STOP", supervisor])

        assert {:error, %{kind: :program_timeout, details: %{handle: ^program}}} =
                 Program.close(program, 200)

        assert {_, 0} = System.cmd("kill", ["-CONT", supervisor])
        assert {:ok, %{pane_cleanup: :removed}} = Program.close(program, 10_000)
      end)
    end

    test "close preserves removal evidence if the supervisor is suspended" do
      with_program_server(fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/true"])
        assert {:ok, %{exit: {:status, 0}}} = await(program)
        supervisor = Process.whereis(LibTmux.Program.Supervisor)
        :ok = :sys.suspend(supervisor)
        closing = Task.async(fn -> Program.close(program, 300) end)

        outcome =
          try do
            Task.yield(closing, 800)
          after
            :ok = :sys.resume(supervisor)
          end

        assert {:ok,
                {:error,
                 %{
                   kind: :program_timeout,
                   phase: :owner_retirement,
                   details: %{pane_cleanup: :removed, application: %{exit: {:status, 0}}}
                 }}} = outcome

        assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
        assert pane.id == target.id
      end)
    end

    test "captures the last unterminated row of a bounded screen after output pressure" do
      with_program_server(fn server, target ->
        source = ~S"""
        /usr/bin/awk 'BEGIN {
          for (i=1; i<=125000; i++) printf "%06d 0123456789012345678901234567890123456789\n", i
        }'
        printf final-marker
        """

        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])

        assert {:ok, %{exit: {:status, 0}, screen: screen, history: history}} =
                 Program.await(program, 6_000)

        assert is_binary(screen)
        assert byte_size(screen) <= 65_536
        assert screen =~ "final-marker"
        refute screen =~ "000001 "
        assert %{retained: retained, discarded: discarded} = history
        assert retained in 1..2_000
        assert discarded > 100_000

        IO.puts(
          JSON.encode!(%{
            pressure_rows: 125_000,
            screen_bytes: byte_size(screen),
            history: history
          })
        )
      end)
    end

    test "a refused split beside a command-error hook leaves foreign panes alone" do
      with_program_server(fn server, target ->
        tmux!(server, "new-session", ["-d", "-s", "keep", "/bin/cat"])
        tmux!(server, "split-window", ["-d", "-t", target.id, "/bin/cat"])
        tmux!(server, "set-option", ["-g", "remain-on-exit", "off"])

        variants = [
          {"exit 1", fn v -> ["display-message -p -t #{v} '\#{E:hook_flag_F}'"] end},
          {"exit 0",
           fn v -> ["display-message -p -t #{v} '\#{E:hook_flag_F}'", "run-shell true"] end},
          {"exit 0 with receipt",
           fn v ->
             [
               "display-message -p 'libtmux-program '",
               "display-message -p -t #{v} '\#{E:hook_flag_F}'",
               "run-shell true"
             ]
           end}
        ]

        for {_label, hook_fn} <- variants, victim <- [:user, :program] do
          {victim_id, other} =
            case victim do
              :user ->
                id =
                  tmux!(server, "new-window", [
                    "-d",
                    "-P",
                    "-F",
                    ~S(#{pane_id}),
                    "-t",
                    "keep:",
                    "/bin/cat"
                  ])
                  |> String.trim()

                {id, nil}

              :program ->
                tmux!(server, "select-layout", ["-t", target.id, "even-vertical"])
                {:ok, p} = Program.start(server, target, ["/bin/sleep", "60"], timeout: 10_000)
                {p.pane.id, p}
            end

          for {cmd, idx} <- Enum.with_index(hook_fn.(victim_id)) do
            tmux!(server, "set-hook", ["-g", "command-error[#{idx}]", cmd])
          end

          tmux!(server, "resize-pane", ["-t", target.id, "-y", "1"])

          result =
            Program.run(server, target, ["/bin/echo", "never"],
              size: {:cells, 30_000},
              timeout: 2_500
            )

          tmux!(server, "set-hook", ["-gu", "command-error"])

          assert {:error, %{kind: :command_error, phase: :command, details: details}} = result
          refute Map.has_key?(details, :pane_id)
          refute Map.has_key?(details, :handle)
          refute Map.has_key?(details, :stdout)
          assert victim_id in pane_ids(server)

          case other do
            nil ->
              assert [] = Task.Supervisor.children(LibTmux.Program.Supervisor)
              tmux!(server, "kill-pane", ["-t", victim_id])

            p ->
              assert {:ok, %{exit: {:signal, 15}, pane_cleanup: :removed}} =
                       Program.close(p, 5_000)

              assert [] = Task.Supervisor.children(LibTmux.Program.Supervisor)
          end
        end
      end)
    end

    test "a refused split with stderr and matching stdout leaks no pane or slot" do
      root = TmuxPath.private_directory(System.tmp_dir!(), "program-split-stderr")
      on_exit(fn -> File.rm_rf!(root) end)
      reply_file = Path.join(root, "reply")

      executable =
        tmux_wrapper(
          ~S"""
          #include <stdio.h>
          #include <string.h>
          #include <unistd.h>

          int main(int argc, char **argv) {
              for (int i = 1; i < argc; i++) {
                  if (!strstr(argv[i], "split-window ")) continue;
                  FILE *f = fopen(REPLY_PATH, "r");
                  if (!f) break;
                  char line[256];
                  while (fgets(line, sizeof line, f)) fputs(line, stdout);
                  fclose(f);
                  fputs("no space for a new pane\n", stderr);
                  return 0;
              }
              execv(TMUX_PATH, argv);
              return 127;
          }
          """,
          ["-DREPLY_PATH=#{inspect(reply_file)}"]
        )

      with_program_server(executable, fn server, target ->
        tmux!(server, "new-session", ["-d", "-s", "keep", "/bin/cat"])

        [victim_id, victim_pid] =
          tmux!(server, "display-message", ["-p", "-t", "keep:", ~S(#{pane_id} #{pane_pid})])
          |> String.split()

        File.write!(reply_file, "libtmux-program \n#{victim_id}:#{victim_pid}:1\n")

        result = Program.run(server, target, ["/bin/echo", "never"], timeout: 2_500)
        File.rm!(reply_file)

        assert {:error, %{kind: :command_error, phase: :command, details: details}} = result
        refute Map.has_key?(details, :pane_id)
        refute Map.has_key?(details, :handle)
        refute Map.has_key?(details, :stdout)
        assert victim_id in pane_ids(server)
        assert [] = Task.Supervisor.children(LibTmux.Program.Supervisor)
      end)
    end

    test "a pane start works when the server socket directory contains spaces" do
      parent = TmuxPath.private_directory("/tmp", "program dir")
      on_exit(fn -> File.rm_rf!(parent) end)

      with_program_server(
        TmuxPath.executable(),
        fn server, target ->
          assert server.socket =~ "program dir"

          assert {:ok, %{exit: {:status, 7}, pane_cleanup: :removed}} =
                   Program.run(server, target, ["/bin/sh", "-c", "exit 7"])
        end,
        root: parent
      )
    end

    test "a replacement immediately before dispatch receives no input from the old handle" do
      executable = replacing_tmux()

      with_program_server(executable, fn server, target ->
        {:ok, program} = Program.start(server, target, ["/bin/cat"])
        assert {:ok, %{screen: screen}} = Program.screen(program)
        assert is_binary(screen)

        assert {:error, %{kind: :program_pane_unavailable, phase: :input, certainty: :no_write}} =
                 Program.send_text(program, "late-input")

        assert {:ok, %{cleanup: :retired, screen: {:error, _}}} = await(program)
        matched = %{server | executable: TmuxPath.executable()}
        assert {:ok, _} = Pane.send_text(matched, program.pane, "replacement-input")
        assert {:ok, _} = Pane.send_keys(matched, program.pane, ["Enter"])
        screen = wait_for_screen(matched, program.pane, "replacement-input", Deadline.new(1_000))
        refute screen =~ "late-input"
      end)
    end
  end

  @tag skip: if(@supported, do: "requires a release below 3.8", else: false)
  test "unsupported release refuses before creating an application pane or socket" do
    with_program_server(fn server, target ->
      directory = Path.dirname(server.socket)
      entries = File.ls!(directory)

      {:ok, %{daemon_version: observed}} = Server.capabilities(server)

      for refusal <- [
            Program.capabilities(server, target),
            Program.start(server, target, ["/usr/bin/true"]),
            Program.run(server, target, ["/usr/bin/true"])
          ] do
        assert {:error, %{kind: :unsupported_program_profile, certainty: :no_write} = error} =
                 refusal

        assert %{observed: ^observed, required: "3.8", remedy: "Use tmux 3.8" <> _} =
                 error.details

        assert error.details.claims == ~w(program-argv program-owned)
      end

      assert pane_ids(server) == [target.id]
      assert File.ls!(directory) == entries
    end)
  end

  defp await(program), do: Program.await(program, 3_000)

  defp pane_ids(server),
    do: server |> Server.snapshot!() |> Snapshot.panes() |> Enum.map(& &1.id) |> Enum.sort()

  defp replace_pane(server, pane, flags) do
    command = if flags == [], do: ["/bin/sleep", "60"], else: []
    tmux!(server, "respawn-pane", ["-k"] ++ flags ++ ["-t", pane.id] ++ command)
  end

  # tmux runs no hook for a respawn that a hook makes.
  defp replace_from_hook(server, target, pane, flags) do
    respawn = Command.new("respawn-pane", ["-k"] ++ flags ++ ["-t", pane.id])
    tmux!(server, "set-hook", ["-g", "window-renamed", Command.render(respawn)])
    tmux!(server, "rename-window", ["-t", target.id, "renamed#{System.unique_integer()}"])
    tmux!(server, "set-hook", ["-gu", "window-renamed"])
  end

  # A new terminal often has the name of the old one. Make it so.
  defp keep_origin(server, pane) do
    value = ~S(#{pane_tty} #{pane_start_command})
    tmux!(server, "set-option", ["-pF", "-t", pane.id, "@libtmux_program_origin", value])
  end

  defp tmux!(server, command, arguments) do
    assert {:ok, %{stdout: output}} = Server.run(server, Command.new(command, arguments))
    output
  end

  # Runs the function while a hook of the user keeps every later hook waiting.
  defp with_held_hooks(server, target, fun) do
    wait = Enum.join([TmuxPath.executable(), "-S", server.socket, "wait-for", "hold"], " ")
    hook = Command.render(Command.new("run-shell", [wait]))
    tmux!(server, "set-hook", ["-g", "window-renamed", hook])
    tmux!(server, "rename-window", ["-t", target.id, "held"])
    tmux!(server, "set-hook", ["-gu", "window-renamed"])

    try do
      fun.()
    after
      tmux!(server, "wait-for", ["-S", "hold"])
    end
  end

  # The mark's option is still set, so tmux has not run the program's own hook.
  # A launcher can exit 122 too, so that status does not give a replacement away.
  defp wait_for_held_pane(server, program, expected, deadline) do
    format = ~S(#{pane_dead}:#{pane_dead_status}:#{@libtmux_program_generation})
    wait_for_format(server, program.pane, format, "#{expected}:#{program.generation}", deadline)
  end

  defp wait_for_format(server, pane, format, expected, deadline) do
    state = tmux!(server, "display-message", ["-p", "-t", pane.id, format])

    if state != expected <> "\n" do
      assert Deadline.remaining(deadline) > 0, "the pane shows #{inspect(state)}"
      Process.sleep(10)
      wait_for_format(server, pane, format, expected, deadline)
    end
  end

  defp refute_slot(program) do
    {lease, _ticket} = program.lease
    refute Process.alive?(lease)
    refute Process.alive?(program.owner)
    refute lease in Task.Supervisor.children(LibTmux.Program.Supervisor)
    assert File.ls!(Path.dirname(program.server.socket)) == ["tmux.sock"]
  end

  # The launcher starts its program after the listener accepts it, and the
  # startup task removes the listener once the program runs.
  defp wait_for_live_program(server, target, deadline) do
    assert Deadline.remaining(deadline) > 0
    panes = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.reject(&(&1.id == target.id))

    with [pane] <- panes,
         ["tmux.sock"] <- File.ls!(Path.dirname(server.socket)) do
      {:ok, pane} = Ref.from_observation(pane)
      pane
    else
      _ ->
        Process.sleep(10)
        wait_for_live_program(server, target, deadline)
    end
  end

  defp wait_for_pid(server, pane, deadline) do
    remaining = Deadline.remaining(deadline)
    assert remaining > 0
    screen = Pane.capture!(server, pane, timeout: remaining)

    case Regex.run(~r/ready:(\d+)/, screen) do
      [_, pid] ->
        String.to_integer(pid)

      _ ->
        Process.sleep(10)
        wait_for_pid(server, pane, deadline)
    end
  end

  defp supervisor(program) do
    [_, pid] = Regex.run(~r/^PPid:\s+(\d+)$/m, File.read!("/proc/#{program.pid}/status"))
    pid
  end

  defp faulting_tmux do
    tmux_wrapper(~S"""
    #include <string.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
        for (int i = 1; i < argc; i++)
            if (strstr(argv[i], "set-hook ") != NULL) return 7;
        execv(TMUX_PATH, argv);
        return 127;
    }
    """)
  end

  defp late_removal_tmux do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-removal")
    on_exit(fn -> File.rm_rf!(root) end)
    delay = Path.join(root, "delay")
    noise = Path.join(root, "noise")
    File.touch!(delay)

    executable =
      tmux_wrapper(
        ~S"""
        #include <stdio.h>
        #include <string.h>
        #include <sys/wait.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            for (int i = 1; i < argc; i++) {
                int delay = strstr(argv[i], "kill-pane ") && unlink(DELAY_PATH) == 0;
                int noise = strstr(argv[i], "list-commands ") && unlink(NOISE_PATH) == 0;
                if (!delay && !noise) continue;
                pid_t client = fork();
                if (client == 0) {
                    execv(TMUX_PATH, argv);
                    _exit(127);
                }
                int status;
                if (client < 0 || waitpid(client, &status, 0) != client || status != 0) return 126;
                if (delay) sleep(3);
                if (noise) puts("unrelated output");
                return 0;
            }
            execv(TMUX_PATH, argv);
            return 127;
        }
        """,
        ["-DDELAY_PATH=#{inspect(delay)}", "-DNOISE_PATH=#{inspect(noise)}"]
      )

    {executable, noise}
  end

  # While the fault file names a reply, each guarded command gets that reply.
  defp uncertain_tmux do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-uncertain")
    on_exit(fn -> File.rm_rf!(root) end)
    fault = Path.join(root, "fault")

    executable =
      tmux_wrapper(
        ~S"""
        #include <stdio.h>
        #include <string.h>
        #include <sys/wait.h>
        #include <unistd.h>

        static int cut(char **argv) {
            int output[2], status;
            char reply[512];
            if (pipe(output) != 0) return 126;
            pid_t client = fork();
            if (client == 0) {
                dup2(output[1], STDOUT_FILENO);
                close(output[0]);
                close(output[1]);
                execv(TMUX_PATH, argv);
                _exit(127);
            }
            close(output[1]);
            ssize_t size = read(output[0], reply, sizeof reply);
            if (client < 0 || waitpid(client, &status, 0) != client || status != 0) return 126;
            return size <= 0 || write(STDOUT_FILENO, reply, size / 2) == size / 2 ? 0 : 126;
        }

        int main(int argc, char **argv) {
            char reply[16] = "";
            int guard = 0;
            FILE *fault = fopen(FAULT_PATH, "r");
            if (fault != NULL) {
                if (fgets(reply, sizeof reply, fault) == NULL) return 126;
                fclose(fault);
            }
            for (int i = 1; i < argc; i++) {
                if (strcmp(argv[i], "if-shell") == 0) guard = 1;
                char *started = guard ? strstr(argv[i], "#{start_time}") : NULL;
                if (started == NULL || strcmp(reply, "other_daemon") != 0) continue;
                const char *tail = started + strlen("#{start_time}");
                memmove(started + 1, tail, strlen(tail) + 1);
                started[0] = '1';
            }
            if (guard && strcmp(reply, "cut") == 0) return cut(argv);
            if (guard && strcmp(reply, "failed") == 0) return 7;
            if (guard && strcmp(reply, "late") == 0) return sleep(5) != 0;
            if (argc > 1 && strstr(argv[argc - 1], "kill-pane") != NULL) {
                if (strcmp(reply, "noise") == 0) return puts("noise") < 0;
                if (strcmp(reply, "refused") == 0) return 0;
            }
            execv(TMUX_PATH, argv);
            return 127;
        }
        """,
        ["-DFAULT_PATH=#{inspect(fault)}"]
      )

    {executable, fault}
  end

  # The launcher closes the terminal and exits a second later.
  defp slow_exit_helper do
    helper("""
    {
                int status = program_pane(argv[2], argv[3], argv + 4);
                close(0);
                close(1);
                close(2);
                (void)poll(NULL, 0, 1000);
                return status;
            }
    """)
  end

  # A launcher that runs again waits for the hangup.
  defp slow_start_helper(hangup) do
    helper("""
    {
                if (access(argv[2], F_OK) == -1) {
                    signal(SIGHUP, #{hangup});
                    (void)dprintf(STDOUT_FILENO, "again\\n");
                    pause();
                }
                return program_pane(argv[2], argv[3], argv + 4);
            }
    """)
  end

  defp default_sigttou_helper do
    helper("""
    {
                signal(SIGTTOU, SIG_DFL);
                return program_pane(argv[2], argv[3], argv + 4);
            }
    """)
  end

  defp helper(pane) do
    call = "return program_pane(argv[2], argv[3], argv + 4);"
    patched_helper(call, pane)
  end

  defp patched_helper(target, replacement) do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-helper")
    on_exit(fn -> File.rm_rf!(root) end)
    source = File.read!(Path.join(__DIR__, "../c_src/owned_io.c"))
    assert [before, rest] = String.split(source, target)
    input = Path.join(root, "owned_io.c")
    helper = Path.join(root, "libtmux_io")
    File.write!(input, before <> replacement <> rest)
    compiler = System.get_env("CC", "cc")
    assert {_, 0} = System.cmd(compiler, ["-std=c11", "-O2", "-o", helper, input])
    helper
  end

  defp proc_stat(pid) do
    stat = File.read!("/proc/#{pid}/stat")
    [_comm, rest] = String.split(stat, ") ", parts: 2)
    fields = String.split(rest)

    {Enum.at(fields, 0), String.to_integer(Enum.at(fields, 2)),
     String.to_integer(Enum.at(fields, 5))}
  end

  defp tmux_with_wrong_start_witness do
    tmux_wrapper(~S"""
    #include <string.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
        for (int i = 1; i + 2 < argc; i++) {
            if (strcmp(argv[i], "list-commands") || strcmp(argv[i + 1], "-F")) continue;
            char *started = strstr(argv[i + 2], "#{start_time}");
            if (started != NULL) {
                const char *tail = started + strlen("#{start_time}");
                memmove(started + 1, tail, strlen(tail) + 1);
                started[0] = '1';
            }
        }
        execv(TMUX_PATH, argv);
        return 127;
    }
    """)
  end

  defp wait_for_screen(server, pane, text, deadline) do
    assert Deadline.remaining(deadline) > 0
    assert {:ok, %{value: screen}} = Pane.capture(server, pane)

    if String.contains?(screen, text) do
      screen
    else
      Process.sleep(10)
      wait_for_screen(server, pane, text, deadline)
    end
  end

  defp replacing_tmux do
    tmux_wrapper(~S"""
    #include <string.h>
    #include <sys/wait.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
        const char *socket_path = NULL;
        int sending = 0;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "-S") == 0 && i + 1 < argc)
                socket_path = argv[i + 1];
            if (strcmp(argv[i], "send-keys") == 0 || strstr(argv[i], "send-keys ") != NULL)
                sending = 1;
        }
        if (sending && socket_path) {
            pid_t replacement = fork();
            if (replacement == 0) {
                execl(TMUX_PATH, TMUX_PATH, "-N", "-S", socket_path,
                      "respawn-pane", "-k", "-t", "%1", "/bin/cat", "--", (char *)NULL);
                _exit(127);
            }
            int status;
            if (replacement < 0 || waitpid(replacement, &status, 0) != replacement ||
                !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 125;
        }
        execv(TMUX_PATH, argv);
        return 127;
    }
    """)
  end

  defp slow_setup_tmux do
    directory = TmuxPath.private_directory(System.tmp_dir!(), "program-cleanup-fault")
    on_exit(fn -> File.rm_rf!(directory) end)
    fault = Path.join(directory, "block-kill-pane")
    receipt = Path.join(directory, "setup-ready")

    executable =
      tmux_wrapper(
        ~S"""
        #include <fcntl.h>
        #include <string.h>
        #include <sys/wait.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            for (int i = 1; i < argc; i++) {
                if (strstr(argv[i], "kill-pane ") && access(FAULT_PATH, F_OK) == 0) return 7;
                if (strstr(argv[i], "set-hook ") == NULL) continue;
                pid_t setup = fork();
                if (setup == 0) {
                    execv(TMUX_PATH, argv);
                    _exit(127);
                }
                int status;
                if (setup < 0 || waitpid(setup, &status, 0) != setup || status != 0) return 126;
                int marker = open(RECEIPT, O_WRONLY | O_CREAT, 0600);
                if (marker < 0) return 126;
                close(marker);
                sleep(3);
                return 0;
            }
            execv(TMUX_PATH, argv);
            return 127;
        }
        """,
        ["-DFAULT_PATH=#{inspect(fault)}", "-DRECEIPT=#{inspect(receipt)}"]
      )

    {executable, fault, receipt}
  end

  defp blocked_split_tmux do
    directory = TmuxPath.private_directory(System.tmp_dir!(), "program-split-fault")
    on_exit(fn -> File.rm_rf!(directory) end)
    receipt = Path.join(directory, "split-ready")

    executable =
      tmux_wrapper(
        ~S"""
        #include <fcntl.h>
        #include <string.h>
        #include <unistd.h>

        int main(int argc, char **argv) {
            for (int i = 1; i < argc; i++) {
                if (!strstr(argv[i], "split-window ")) continue;
                int marker = open(RECEIPT, O_WRONLY | O_CREAT | O_EXCL, 0600);
                if (marker < 0) return 126;
                close(marker);
                sleep(8);
                return 125;
            }
            execv(TMUX_PATH, argv);
            return 127;
        }
        """,
        ["-DRECEIPT=#{inspect(receipt)}"]
      )

    {executable, receipt}
  end

  defp wait_for_file(path, deadline) do
    unless File.exists?(path) do
      assert Deadline.remaining(deadline) > 0
      Process.sleep(10)
      wait_for_file(path, deadline)
    end
  end

  defp wait_for_absence(path, deadline) do
    if File.exists?(path) do
      assert Deadline.remaining(deadline) > 0
      Process.sleep(10)
      wait_for_absence(path, deadline)
    end
  end

  defp wait_for_panes(server, expected, deadline) do
    ids =
      server
      |> Server.snapshot!()
      |> Snapshot.panes()
      |> Enum.map(& &1.id)

    if Enum.sort(ids) != Enum.sort(expected) do
      assert Deadline.remaining(deadline) > 0
      Process.sleep(10)
      wait_for_panes(server, expected, deadline)
    end
  end

  defp wait_for_test do
    receive do
    after
      10_000 -> :ok
    end
  end

  # Returns the longest single argument that runs. A size that passes the check
  # and then fails inside tmux matches neither clause.
  defp largest_argv(_server, _target, fits, refused) when refused - fits == 1, do: fits

  defp largest_argv(server, target, fits, refused) do
    bytes = div(fits + refused, 2)

    case Program.run(server, target, ["/usr/bin/true", String.duplicate("x", bytes)]) do
      {:ok, %{exit: {:status, 0}}} ->
        largest_argv(server, target, bytes, refused)

      {:error, %{kind: :invalid_program_argv, certainty: :no_write}} ->
        largest_argv(server, target, fits, bytes)
    end
  end

  # A tmux that appends each client's arguments to a log before it runs.
  defp recording_tmux do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-tmux-recorder")
    on_exit(fn -> File.rm_rf!(root) end)
    log = Path.join(root, "sent")
    executable = Path.join(root, "tmux-recorder")

    File.write!(executable, """
    #!/bin/sh
    { for argument in "$@"; do printf '%s\\037' "$argument"; done; printf '\\036'; } >> '#{log}'
    exec '#{TmuxPath.executable()}' "$@"
    """)

    File.chmod!(executable, 0o700)
    {executable, log}
  end

  # Each command name with the flags sent for it, across the logged clients.
  # A guarded action is the body of `if-shell`, as `Command.render/1` writes it.
  defp sent_commands(log) do
    for record <- String.split(log, <<0x1E>>, trim: true),
        ["-N", "-u", "-S", _socket | command] = String.split(record, <<0x1F>>),
        [name | arguments] <- nested_commands(command),
        reduce: %{} do
      sent ->
        flags =
          arguments
          |> Enum.take_while(&(&1 != "--"))
          |> Enum.filter(&(&1 =~ ~r/\A-[A-Za-z]\z/))

        Map.update(sent, name, flags, &Enum.uniq(&1 ++ flags))
    end
  end

  defp nested_commands(["if-shell", "-F", "-t", _pane, _condition, body, ""]) do
    rendered =
      for command <- String.split(body, " ; ") do
        [name | arguments] = String.split(command, " ")

        decoded =
          for argument <- arguments do
            for [_, byte] <- Regex.scan(~r/\\([0-7]{3})/, argument),
                into: "",
                do: <<String.to_integer(byte, 8)>>
          end

        [name | decoded]
      end

    [["if-shell", "-F", "-t"] | rendered]
  end

  defp nested_commands(command), do: [Enum.drop(command, -1)]

  defp tmux_wrapper(contents, definitions \\ []) do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-tmux-wrapper")
    on_exit(fn -> File.rm_rf!(root) end)
    source = Path.join(root, "fault.c")
    executable = Path.join(root, "tmux-fault")

    File.write!(source, contents)

    tmux_path = TmuxPath.executable()
    compiler = System.get_env("CC", "cc")

    assert {_, 0} =
             System.cmd(
               compiler,
               ["-DTMUX_PATH=#{inspect(tmux_path)}" | definitions] ++ ["-o", executable, source]
             )

    executable
  end

  defp with_program_server(fun), do: with_program_server(TmuxPath.executable(), fun)

  defp with_program_server(executable, fun, options \\ []) do
    {socket, identities} =
      Server.with_owned([executable: executable] ++ options, fn server ->
        Server.new_session!(server, "program", command: {:argv, ["/bin/cat"]})
        pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
        {:ok, target} = Ref.from_observation(pane)

        assert {:ok, %{stdout: daemon_pid}} =
                 Server.run(server, Command.new("display-message", ["-p", ~S"#{pid}"]))

        pid = daemon_pid |> String.trim() |> String.to_integer()
        identities = Enum.map([pid, pane.pid], &Processes.identity!/1)

        fun.(server, target)

        {server.socket, identities}
      end)

    assert :ok = Processes.await_exit(identities)
    refute File.exists?(socket)
  end
end
