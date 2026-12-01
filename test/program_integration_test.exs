defmodule LibTmux.ProgramIntegrationTest do
  use ExUnit.Case, async: false

  alias LibTmux.{Deadline, Pane, Program, Ref, Selection, Server, Snapshot}
  alias LibTmux.Test.{Processes, TmuxPath}

  @moduletag :integration

  @supported (case TmuxPath.available() do
                nil -> false
                executable -> System.cmd(executable, ["-V"]) == {"tmux 3.8\n", 0}
              end)

  describe "on tmux 3.8" do
    @describetag skip: if(@supported, do: false, else: "requires tmux 3.8")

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

    test "captures the last unterminated row of a bounded screen after output pressure" do
      with_program_server(fn server, target ->
        source = "/usr/bin/seq 1 40000; printf final-marker"
        {:ok, program} = Program.start(server, target, ["/bin/sh", "-c", source])
        assert {:ok, %{exit: {:status, 0}, screen: screen}} = await(program)
        assert is_binary(screen)
        assert byte_size(screen) <= 65_536
        assert screen =~ "final-marker"
        assert "1" not in String.split(screen, "\n")
      end)
    end
  end

  @tag skip: if(@supported, do: "requires a release other than 3.8", else: false)
  test "unsupported release refuses before creating an application pane or socket" do
    with_program_server(fn server, target ->
      directory = Path.dirname(server.socket)
      entries = File.ls!(directory)

      assert {:error, %{kind: :unsupported_program_profile, certainty: :no_write}} =
               Program.start(server, target, ["/usr/bin/true"])

      assert [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
      assert pane.id == target.id
      assert File.ls!(directory) == entries
    end)
  end

  defp await(program), do: Program.await(program, 3_000)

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

  defp faulting_tmux do
    root = TmuxPath.private_directory(System.tmp_dir!(), "program-fault")
    on_exit(fn -> File.rm_rf!(root) end)
    source = Path.join(root, "fault.c")
    executable = Path.join(root, "tmux-fault")

    File.write!(source, ~S"""
    #include <string.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
        for (int i = 1; i < argc; i++)
            if (strcmp(argv[i], "remain-on-exit-format") == 0) return 7;
        argv[0] = TMUX_PATH;
        execv(argv[0], argv);
        return 127;
    }
    """)

    tmux_path = TmuxPath.executable()
    compiler = System.get_env("CC", "cc")

    assert {_, 0} =
             System.cmd(compiler, ["-DTMUX_PATH=#{inspect(tmux_path)}", "-o", executable, source])

    executable
  end

  defp with_program_server(fun), do: with_program_server(TmuxPath.executable(), fun)

  defp with_program_server(executable, fun) do
    {socket, identities} =
      Server.with_owned([executable: executable], fn server ->
        Server.new_session!(server, "program", command: {:argv, ["/bin/cat"]})
        pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
        {:ok, target} = Ref.from_observation(pane)
        [_, _, daemon_pid, _] = String.split(pane.server_instance, ":")
        identities = Enum.map([String.to_integer(daemon_pid), pane.pid], &Processes.identity!/1)

        fun.(server, target)

        {server.socket, identities}
      end)

    assert :ok = Processes.await_exit(identities)
    refute File.exists?(socket)
  end
end
