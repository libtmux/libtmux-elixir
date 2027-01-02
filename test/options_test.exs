defmodule LibTmux.OptionsTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Options, Program, Ref, Server}
  alias LibTmux.Server.Daemon

  test "validates keyword lists, allowed keys, unique validate, timeouts, paths, and env maps" do
    assert :ok = Options.keyword(timeout: 100)
    assert {:error, %Error{kind: :invalid_command, path: [:options]}} = Options.keyword(:bad)

    assert :ok = Options.known([timeout: 100], [:timeout])

    assert {:error, %Error{kind: :invalid_command, path: [:options, :extra]}} =
             Options.known([extra: true], [:timeout])

    assert {:ok, [timeout: 50]} = Options.unique_validate([timeout: 50], timeout: 100)

    assert {:error, :invalid_options} =
             Options.unique_validate([timeout: 50, timeout: 60], timeout: 100)

    assert {:ok, 1} = Options.timeout(1)
    assert {:ok, 600_000} = Options.timeout(600_000)

    assert {:error, %Error{kind: :invalid_command, path: [:options, :timeout]}} =
             Options.timeout(0)

    assert {:error, %Error{kind: :invalid_command, path: [:options, :timeout]}} =
             Options.timeout(600_001)

    assert Options.path?("/usr/bin/tmux")
    refute Options.path?("tmux")
    refute Options.path?("/usr/bin/tmux" <> <<0>>)

    assert Options.env_map?(%{"PATH" => "/usr/bin"})
    refute Options.env_map?(%{PATH: "/usr/bin"})
    refute Options.env_map?(%{"PATH" => 1})
  end

  test "Program and Startup inspect output hides internal fields" do
    server =
      Server.new(
        executable: "/usr/bin/tmux",
        socket: "/tmp/secret.sock",
        env: %{"TOKEN" => "shh"}
      )

    ref = %Ref{entity: :pane, id: "%1", server_instance: "inst-secret"}
    witness = %{pid: 1, start_ticks: 1, executable_sha256: String.duplicate("a", 64)}

    program = %Program{
      server: server,
      pane: ref,
      owner: self(),
      pid: 42,
      launcher: 43,
      generation: "gen-secret",
      lease: make_ref(),
      daemon_witness: witness
    }

    startup = %Program.Startup{
      server: server,
      pane: ref,
      launcher: 43,
      channel: "channel-secret",
      generation: "gen-secret",
      launcher_instance: "launch-secret",
      lease: make_ref(),
      daemon_witness: witness
    }

    for struct <- [program, startup] do
      rendered = inspect(struct)
      refute rendered =~ "channel-secret"
      refute rendered =~ "gen-secret"
      refute rendered =~ "inst-secret"
      refute rendered =~ "secret.sock"
      refute rendered =~ "shh"
    end
  end

  test "Daemon.control_identity/2 returns :timeout instead of :not_owned when the owner stalls" do
    parent = self()

    stalled =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, {:control_identity, _socket}} ->
            send(parent, :stalled_call)
            Process.sleep(500)
        end
      end)

    server = %Server{
      executable: "/usr/bin/tmux",
      socket: "/tmp/stalled.sock",
      cwd: "/tmp",
      env: %{},
      daemon: stalled
    }

    assert {:error, %Error{kind: :timeout, phase: :validation, certainty: :no_write}} =
             Daemon.control_identity(server, 20)

    assert_receive :stalled_call, 100
    Process.exit(stalled, :kill)
  end
end
