defmodule LibTmux.OneShotTest do
  use ExUnit.Case, async: true

  alias LibTmux.Test.{Child, Recorder}
  alias LibTmux.Transport.OneShot

  @moduletag :integration
  @moduletag reason: "Qualifies owned external process I/O, limits and retirement on Linux"

  setup_all do
    peer = Recorder.build()
    on_exit(fn -> File.rm!(peer) end)
    {:ok, peer: peer}
  end

  test "stdout, stderr and process exit remain separate byte evidence", %{peer: peer} do
    assert {:ok, result} =
             OneShot.run(peer, ["bytes"], max_stdout_bytes: 5, max_stderr_bytes: 3, max_chunks: 2)

    assert result.stdout == <<"out", 0, 255>>
    assert result.stderr == "err"
    assert result.exit_status == 7
    assert result.cleanup == :retired
  end

  test "output overload retains the exact prefix and retires the producer", %{peer: peer} do
    assert {:error, error} = OneShot.run(peer, ["flood"], max_stdout_bytes: 64)
    assert error.kind == :resource_limit
    assert error.certainty == :unknown
    assert error.details.reason == :stdout_bytes
    assert error.details.stdout == String.duplicate("x", 64)
    assert error.details.cleanup == :retired
  end

  test "the deadline can expire after startup and before the first write", %{peer: peer} do
    marker = peer <> ".started"
    on_exit(fn -> File.rm(marker) end)

    for {timeout, expected} <- [{300, :timeout}, {5_000, :resource_limit}] do
      assert {:error, error} =
               OneShot.run(peer, ["flood", marker],
                 timeout: timeout,
                 max_stdout_bytes: 64,
                 env: %{}
               )

      first_step = File.read(marker)

      diagnostic =
        {first_step, error.kind, error.phase, byte_size(Map.get(error.details, :stdout, "")),
         error.details.cleanup}

      assert {:ok, started} = first_step, inspect(diagnostic)
      assert started =~ ~r/^[0-9]+[.][0-9]+/
      File.rm!(marker)
      assert error.kind == expected
      assert error.phase == :capture
      assert error.details.cleanup == :retired
      prefix = if expected == :timeout, do: "", else: String.duplicate("x", 64)
      assert error.details.stdout == prefix
    end
  end

  test "a combined byte budget bounds stdout and stderr together", %{peer: peer} do
    assert {:error, error} = OneShot.run(peer, ["bytes"], max_total_bytes: 5)
    assert error.kind == :resource_limit
    assert error.details.reason == :total_bytes
    assert byte_size(error.details.stdout) + byte_size(error.details.stderr) == 5
    assert error.details.cleanup == :retired
  end

  test "one deadline returns partial bytes without treating them as success", %{peer: peer} do
    assert {:error,
            %{
              kind: :timeout,
              phase: :capture,
              certainty: :unknown,
              details: %{stdout: "ready", cleanup: :retired}
            }} = OneShot.run(peer, ["hold"], timeout: 300, env: %{})
  end

  test "failed exec proves that the selected program did not start" do
    assert {:error, error} = OneShot.run("/missing-libtmux-executable", [])
    assert error.kind == :launch_failed
    assert error.phase == :spawn
    assert error.certainty == :no_write
    assert error.details.cleanup == :retired
  end

  test "an explicit tmux metadata client leaves its borrowed server alive" do
    fixture = start_supervised!({LibTmux.Test.OwnedTmux, []})
    info = LibTmux.Test.OwnedTmux.info(fixture)
    executable = LibTmux.Test.TmuxPath.executable()

    assert {:ok, result} =
             OneShot.run(executable, [
               "-N",
               "-u",
               "-S",
               info.socket,
               "display-message",
               "-p",
               LibTmux.Format.field("pid")
             ])

    assert {:ok, info.server_pid} ==
             LibTmux.Codec.decode_field(result.stdout, :integer, encoding: :escaped_v1)

    assert {pid, 0} =
             LibTmux.Test.OwnedTmux.command(fixture, ["display-message", "-p", ~S"#{pid}"])

    assert String.trim(pid) == Integer.to_string(info.server_pid)
  end

  test "target environments preserve empty, Unicode and raw byte values", %{peer: peer} do
    assert {:ok, result} =
             OneShot.run(peer, ["env", "EMPTY", "UNICODE", "RAW"],
               env: %{
                 "EMPTY" => "",
                 "UNICODE" => "é日本語",
                 "RAW" => <<255>>,
                 "LD_PRELOAD" => "/missing-libtmux-target-library.so"
               }
             )

    assert result.exit_status == 0
    assert result.stdout == <<"EMPTY=", 0, "UNICODE=é日本語", 0, "RAW=", 255>>
    assert String.contains?(result.stderr, "LD_PRELOAD")
  end

  test "the native target observes stripped and preserved tmux context", %{peer: peer} do
    env = %{"TMUX" => "/run/libtmux-test/followed.sock,1,0", "TMUX_PANE" => "%0"}
    args = ["env", "TMUX", "TMUX_PANE"]

    assert {:ok, %{stdout: "", cleanup: :retired}} = OneShot.run(peer, args, env: env)

    assert {:ok, %{stdout: "TMUX=/run/libtmux-test/followed.sock,1,0" <> <<0, "TMUX_PANE=%0">>}} =
             OneShot.run(peer, args, env: env, keep_tmux_context: true)
  end

  test "fixture calibration and an owned child use the same scheduler count" do
    [executable | args] = Child.argv([:scheduler_info])

    {calibration, 0} =
      System.cmd(executable, args, env: [{"ERL_FLAGS", "+S 2:2"}], stderr_to_stdout: true)

    assert {:ok, %{exit_status: 0, stderr: owned, cleanup: :retired}} =
             OneShot.run(executable, args, env: %{}, timeout: 30_000)

    assert calibration == owned
    assert owned =~ ~r/^schedulers_online=1 cpus_allowed=[0-9,-]+\n$/
  end

  test "a cold BEAM reaches its first step with either context policy" do
    env = %{"TMUX_PANE" => "%9"}

    [executable | args] =
      Child.argv([:scheduler_info, {:stdout, "ready:"}, {:env, ["TMUX_PANE"]}], [])

    # Full environment replacement also removes ERL_FLAGS. Time this VM under
    # its own scheduler settings, independently of the native byte-limit cases.
    startup = 30_000

    for {keep?, expected} <- [{false, "ready:"}, {true, "ready:TMUX_PANE=%9"}] do
      started = System.monotonic_time(:millisecond)

      assert {:ok, %{exit_status: 0, stdout: ^expected, stderr: settings, cleanup: :retired}} =
               OneShot.run(executable, args, env: env, keep_tmux_context: keep?, timeout: startup)

      assert settings =~ ~r/^schedulers_online=[1-9][0-9]* cpus_allowed=[0-9,-]+\n$/
      elapsed = System.monotonic_time(:millisecond) - started

      IO.puts(
        "cold BEAM keep_tmux_context=#{keep?} elapsed_ms=#{elapsed} #{String.trim(settings)}"
      )
    end
  end

  test "an expired admission retains no-write certainty" do
    deadline = LibTmux.Deadline.new(1, now: System.monotonic_time(:millisecond) - 1000)

    assert {:error, %{kind: :timeout, certainty: :no_write, phase: :admission}} =
             OneShot.run("/bin/true", [], deadline: deadline)
  end
end
