defmodule LibTmux.PaneTextWaitIntegrationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Command, Error, Hook, Pane, Ref, Server, Snapshot}
  alias LibTmux.Action.CompletionError
  alias LibTmux.Test.{OwnedTmux, TmuxPath}

  @moduletag :integration
  @moduletag reason: "Uses an owned terminal and observes application output after Enter"

  @program ~S"""
  stty -echo
  printf 'READY\n'
  IFS= read -r note || exit 1
  printf 'SAVED 1\n'
  exec /bin/cat
  """

  test "acknowledged typing times out with the last screen until Enter submits the note" do
    with_note_pane(fn server, ref ->
      assert Pane.wait_for_text!(server, ref, "READY", match: :line) =~ "READY"
      assert :ok = Pane.send_text!(server, ref, "unsubmitted")

      assert {:error, %Error{kind: :timeout, phase: :wait_for_text, details: details}} =
               Pane.wait_for_text(server, ref, "SAVED 1",
                 match: :line,
                 timeout: 650,
                 interval: 5000,
                 max_bytes: 4096
               )

      assert %{
               expected: "SAVED 1",
               match: :line,
               attempts: 1,
               elapsed_ms: elapsed,
               last_screen: screen
             } = details

      assert elapsed >= 650
      assert elapsed < 5000
      assert byte_size(screen) <= 4096
      assert screen =~ "READY"
      refute screen =~ "SAVED 1"

      hook = Command.new("set-hook", ["-g", "after-capture-pane", "wait-for -S capture-seen"])
      assert {:ok, _} = Server.run(server, hook)

      wait =
        Task.async(fn ->
          Pane.wait_for_text(server, ref, "SAVED 1", match: :line, max_bytes: 4096)
        end)

      assert {:ok, _} = Server.run(server, Command.new("wait-for", ["capture-seen"]))
      assert :ok = Pane.send_keys!(server, ref, ["Enter"])

      assert {:ok, %{value: screen, outcome: :completed, details: %{cleanup: :retired}}} =
               Task.await(wait, 7000)

      assert "SAVED 1" in :binary.split(screen, "\n", [:global])
      assert {:ok, %{value: ^screen}} = Pane.wait_for_text(server, ref, "SAVED")
    end)
  end

  test "a missing target and a capture byte limit preserve their original errors" do
    with_note_pane(fn server, ref ->
      assert Pane.wait_for_text!(server, ref, "READY") =~ "READY"

      assert {:error, %Error{kind: :resource_limit, phase: :capture}} =
               Pane.wait_for_text(server, ref, "SAVED 1", max_bytes: 0)

      assert :ok = Pane.kill!(server, ref)

      assert {:error, %CompletionError{result: %{outcome: :failed, details: %{code: :not_found}}}} =
               Pane.wait_for_text(server, ref, "SAVED 1")
    end)
  end

  test "same-client waits verify the daemon on the capture client" do
    with_note_pane(fn server, ref ->
      options = [match: :line, verify: :same_client]
      assert Pane.wait_for_text!(server, ref, "READY", options) =~ "READY"

      stale = %{ref | server_instance: "different-daemon"}

      assert {:error, %Error{kind: :stale_target, certainty: :observed}} =
               Pane.wait_for_text(server, stale, "READY", options)

      assert {:error, %Error{kind: :stale_target, certainty: :no_write}} =
               Pane.wait_for_text(server, stale, "READY", match: :line)
    end)
  end

  for scope <- [:global_session, :session] do
    @scope scope

    test "refuses #{@scope} hooks that can print into captures and waits" do
      with_note_pane(fn server, ref ->
        baseline = Pane.wait_for_text!(server, ref, "READY", match: :line)

        command = Command.new("capture-pane", ["-p", "-t", ref.id, "-S", "0", "-E", "-"])
        assert {:ok, %{stdout: ^baseline}} = Server.run(server, command)

        for verification <- [:preflight, :same_client] do
          assert {:ok, %{value: ^baseline, details: %{stdout: ^baseline}}} =
                   Pane.capture(server, ref, verify: verification, max_bytes: byte_size(baseline))
        end

        target =
          if @scope == :session do
            session =
              server
              |> Server.snapshot!()
              |> Snapshot.sessions()
              |> Enum.find(&(&1.name == "notes"))

            {:ok, session} = Ref.from_observation(session)
            session
          else
            :global_session
          end

        receipt = "hook audit"
        diagnostic = Command.new("display-message", ["-p", receipt])

        if @scope == :global_session do
          assert {:ok, _} = Hook.set(server, target, "after-capture-pane", diagnostic)
        else
          commands = "wait-for -S capture-audit ; " <> Command.render(diagnostic)
          hook = Command.new("set-hook", ["-t", target.id, "after-capture-pane", commands])
          assert {:ok, _} = Server.run(server, hook)
        end

        for verification <- [:preflight, :same_client] do
          assert {:error, %Error{kind: :unqualified_hook, certainty: :observed}} =
                   Pane.capture(server, ref, verify: verification)

          assert {:error, %Error{kind: :unqualified_hook, certainty: :observed}} =
                   Pane.wait_for_text(server, ref, receipt,
                     match: :line,
                     verify: verification
                   )
        end
      end)
    end
  end

  test "an in-flight capture timeout keeps its evidence and the prior screen" do
    with_note_pane(fn server, ref ->
      assert Pane.wait_for_text!(server, ref, "READY") =~ "READY"

      channel = "capture-lock"
      hook = "wait-for -L " <> channel

      assert {:ok, _} =
               Server.run(server, Command.new("set-hook", ["-g", "after-capture-pane", hook]))

      try do
        assert {:error, %Error{kind: :timeout, phase: :capture, details: details}} =
                 Pane.wait_for_text(server, ref, "SAVED 1", timeout: 650, interval: 10)

        assert %{cleanup: :retired, text_wait: %{attempts: 2, last_screen: screen}} = details
        assert screen =~ "READY"
        refute screen =~ "SAVED 1"
      after
        assert {:ok, _} = Server.run(server, Command.new("wait-for", ["-U", channel]))
      end
    end)
  end

  defp with_note_pane(callback) do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    server = Server.new(executable: TmuxPath.executable(), socket: info.socket)

    %{id: id} =
      Server.new_session!(server, "notes", command: {:argv, ["/bin/sh", "-c", @program]})

    snapshot = Server.snapshot!(server)
    assert [%Pane{pid: pid} = pane] = Snapshot.related(snapshot, :session, id, :panes)
    {:ok, ref} = Ref.from_observation(pane)
    watched = OwnedTmux.watch_processes([info.server_pid, info.helper_pid, info.pane_pid, pid])

    try do
      callback.(server, ref)
    after
      assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
      assert :ok = OwnedTmux.await_exit(watched)
      refute File.exists?(Path.dirname(info.socket))
    end
  end
end
