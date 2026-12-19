defmodule LibTmux.OwnedTmuxTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias LibTmux.Test.{OwnedTmux, Processes}

  @moduletag :integration
  @moduletag reason: "Proves real tmux startup, socket isolation and OS process exit"

  test "fixture cleanup reaps its server and pane without affecting another fixture" do
    first = start_supervised!({OwnedTmux, []}, id: :first)
    second = start_supervised!({OwnedTmux, []}, id: :second)
    first_info = OwnedTmux.info(first)
    second_info = OwnedTmux.info(second)

    refute first_info.socket == second_info.socket
    assert {pid, 0} = OwnedTmux.command(first, ["display-message", "-p", ~S"#{pid}"])
    assert String.trim(pid) == Integer.to_string(first_info.server_pid)

    assert {"/bin/cat --\n", 0} =
             OwnedTmux.command(first, [
               "display-message",
               "-p",
               "-t",
               "%0",
               ~S"#{pane_start_command}"
             ])

    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(first)
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(first)

    assert {"fixture\n", 0} =
             OwnedTmux.command(second, ["list-sessions", "-F", ~S"#{session_name}"])

    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(second)
  end

  test "fixture cleanup drains queued control replies before retiring attached clients" do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    assert %{pid: first} = OwnedTmux.attach(fixture)
    assert %{pid: second} = OwnedTmux.attach(fixture)
    watched = OwnedTmux.watch_processes([info.server_pid, info.pane_pid, first, second])

    command = "display-message -p " <> :binary.copy("a", 511) <> "\n"
    assert OwnedTmux.send_control(fixture, second, :binary.copy(command, 256))

    assert {:ok, %{server_exited: true, pane_exited: true, clients_exited: true}} =
             OwnedTmux.close(fixture)

    refute Enum.any?(watched, &Processes.alive?/1)
  end

  test "an abruptly killed fixture owner still releases its OS processes" do
    fixture =
      start_supervised!(%{
        id: :crashing_fixture,
        start: {OwnedTmux, :start_link, [[]]},
        restart: :temporary
      })

    watcher = fixture |> OwnedTmux.info() |> OwnedTmux.watch_exit()

    capture_log(fn ->
      Process.exit(fixture, :kill)
      assert :ok = OwnedTmux.await_exit(watcher)
    end)
  end

  test "a timed-out fixture command raises in the caller without crashing cleanup" do
    fixture = start_supervised!({OwnedTmux, []})
    watcher = fixture |> OwnedTmux.info() |> OwnedTmux.watch_exit()

    error =
      assert_raise LibTmux.Error, fn ->
        OwnedTmux.command(fixture, ["wait-for", "never-signaled"], timeout: 100)
      end

    assert error.kind == :timeout
    assert Process.alive?(fixture)
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
    assert :ok = OwnedTmux.await_exit(watcher)
  end

  test "an invalid fixture command option raises in the caller without crashing cleanup" do
    fixture = start_supervised!({OwnedTmux, []})
    watcher = fixture |> OwnedTmux.info() |> OwnedTmux.watch_exit()

    assert_raise ArgumentError, fn ->
      OwnedTmux.command(fixture, ["list-sessions"], timeout: 0)
    end

    assert Process.alive?(fixture)
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
    assert :ok = OwnedTmux.await_exit(watcher)
  end

  test "closing an already-exited fixture returns {:error, :not_running}" do
    fixture =
      start_supervised!(%{
        id: :exited_fixture,
        start: {OwnedTmux, :start_link, [[]]},
        restart: :temporary
      })

    watcher = fixture |> OwnedTmux.info() |> OwnedTmux.watch_exit()

    capture_log(fn ->
      Process.exit(fixture, :kill)
      assert :ok = OwnedTmux.await_exit(watcher)
    end)

    assert {:error, :not_running} = OwnedTmux.close(fixture)
  end

  test "await_pane_exit accepts exit status or signal and errors on dead server or timeout" do
    self_identity = Processes.identity!(String.to_integer(System.pid()))

    assert :ok = Processes.await_pane_exit(self_identity, fn _ -> "1|23|\n" end, 100)
    assert :ok = Processes.await_pane_exit(self_identity, fn _ -> "1||15\n" end, 100)

    assert_raise RuntimeError, ~r/did not record the pane's exit/, fn ->
      Processes.await_pane_exit(self_identity, fn _ -> "0||\n" end, 25)
    end

    dead = {String.to_integer(System.pid()), "stale-instance"}

    assert_raise RuntimeError, ~r/exited before recording the pane's exit/, fn ->
      Processes.await_pane_exit(dead, fn _ -> "1||\n" end, 100)
    end
  end
end
