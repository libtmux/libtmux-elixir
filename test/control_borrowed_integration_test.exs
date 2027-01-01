defmodule LibTmux.ControlBorrowedIntegrationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Command, Control, Error, Server}
  alias LibTmux.Test.{OwnedTmux, TmuxPath}

  @moduletag :integration
  @moduletag reason: "Checks the answering daemon before starting a borrowed control client"

  @moduletag capture_log: true

  @borrowed_control_skip OwnedTmux.borrowed_control_skip(__ENV__)

  setup do
    directory = TmuxPath.private_directory(System.tmp_dir!(), "ltx-qualified")
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
  end

  test "direct, scoped and supervised starts check cleanup before attach", %{directory: directory} do
    fixture = start_supervised!({OwnedTmux, []})
    %{socket: socket} = OwnedTmux.info(fixture)
    trace = Path.expand("attach.log", directory)
    client = Path.expand("recording-tmux", directory)

    # Delegate one-shot reads to the real fixture. Record a control attempt
    # without forwarding it to the daemon.
    File.write!(client, """
    #!/bin/sh
    if [ "$1" = "-V" ]; then echo "tmux client-only"; exit 0; fi
    for arg do
      if [ "$arg" = "-C" ]; then echo attach >> "$TRACE"; exit 99; fi
    done
    exec "$REAL_TMUX" "$@"
    """)

    File.chmod!(client, 0o700)

    server =
      Server.new(
        executable: client,
        socket: socket,
        env: %{"TRACE" => trace, "REAL_TMUX" => TmuxPath.executable()}
      )

    opts = [server: server, session: {:existing, "$0"}, lane: :host_qualified, timeout: 2000]
    assert {:ok, report} = Server.capabilities(server)

    parent =
      start_supervised!(%{
        id: :parent,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    direct = Control.start_link(opts)
    scoped = Control.with_connection(opts, fn _ -> flunk("unqualified control started") end)
    supervised = Supervisor.start_child(parent, Control.child_spec(opts))

    {version, 0} = OwnedTmux.command(fixture, ["display-message", "-p", ~S"#{version}"])
    version = String.trim(version)
    assert report.daemon_version == version

    # Check the production decision against the upstream builds in the matrix.
    if version not in ~w(3.7 3.7a 3.7b 3.7c 3.8 3.8a 3.8b) do
      assert OwnedTmux.borrowed_control_skip(server) =~ "requires a verified backport"
      refute File.exists?(trace), "unqualified control reached the recording client"

      for result <- [direct, scoped] do
        assert {:error, %Error{kind: :unsupported_feature, phase: :connect, certainty: :no_write}} =
                 result
      end

      assert {:error, {%Error{kind: :unsupported_feature, certainty: :no_write}, _}} = supervised

      assert %{state: :unverified, evidence: :backport_required, since: "3.7"} =
               report.borrowed_control

      # The recording transport proved that refusal precedes native attach.
      real = Server.new(executable: TmuxPath.executable(), socket: socket)

      assert {:error, %Error{kind: :unsupported_feature, certainty: :no_write} = refusal} =
               Control.start_link(Keyword.put(opts, :server, real))

      assert Exception.message(refusal) =~ "verified control_backport_sha256"

      # The client executable can differ from the daemon executable.
      client_digest =
        File.read!(client) |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      wrong =
        Server.new(
          executable: client,
          socket: socket,
          env: server.env,
          control_backport_sha256: client_digest
        )

      assert {:ok, %{borrowed_control: %{state: :unverified, evidence: :digest_mismatch}}} =
               Server.capabilities(wrong)

      refute OwnedTmux.borrowed_control_skip(wrong)

      assert {:error, %Error{certainty: :no_write}} =
               Control.start_link(Keyword.put(opts, :server, wrong))

      refute File.exists?(trace)
    else
      refute OwnedTmux.borrowed_control_skip(server)
      assert %{state: :qualified, evidence: :upstream_release} = report.borrowed_control
      assert File.read!(trace) == "attach\nattach\nattach\n"
    end

    assert {:ok, %{stdout: "fixture\n", exit_status: 0}} =
             Server.run(server, Command.new("list-sessions", ["-F", ~S"#{session_name}"]))

    assert OwnedTmux.alive?(fixture)
    assert {:ok, %{server_exited: true, pane_exited: true}} = OwnedTmux.close(fixture)
  end

  @tag skip: @borrowed_control_skip
  test "a retired client cannot reconnect through a replacement socket", %{directory: dir} do
    first = start_supervised!(Supervisor.child_spec({OwnedTmux, []}, id: :first))
    other = start_supervised!(Supervisor.child_spec({OwnedTmux, []}, id: :other))
    socket = Path.join(dir, "current")
    File.ln_s!(OwnedTmux.info(first).socket, socket)

    server =
      Server.new(
        executable: TmuxPath.executable(),
        socket: socket,
        control_backport_sha256: TmuxPath.backport_sha256()
      )

    assert {:ok, %{borrowed_control: decision}} = Server.capabilities(server)
    assert decision.state == :qualified

    if TmuxPath.backport_sha256() && decision.evidence != :upstream_release,
      do: assert(decision.evidence == :verified_backport)

    opts = [server: server, session: {:existing, "$0"}, lane: :host_qualified, timeout: 1500]
    assert {:ok, root, control} = Control.start_link(opts)

    try do
      assert :ok = Control.close(control)
      incoming = socket <> ".new"
      File.ln_s!(OwnedTmux.info(other).socket, incoming)
      File.rename!(incoming, socket)
      assert {:error, %Error{}} = Control.reconnect(control)

      assert {"0\n", 0} =
               OwnedTmux.command(other, ["display-message", "-p", ~S"#{session_attached}"])

      assert OwnedTmux.alive?(first) and OwnedTmux.alive?(other)
    after
      Supervisor.stop(root)
    end
  end

  @tag skip: @borrowed_control_skip
  test "a restarted root can retry qualification without spending its next epoch", %{
    directory: dir
  } do
    fixture = start_supervised!({OwnedTmux, []})
    original = OwnedTmux.info(fixture).socket
    socket = Path.join(dir, "selected")
    File.ln_s!(original, socket)

    server =
      Server.new(
        executable: TmuxPath.executable(),
        socket: socket,
        control_backport_sha256: TmuxPath.backport_sha256()
      )

    spec = Control.child_spec(server: server, session: {:existing, "$0"}, lane: :host_qualified)

    parent =
      start_supervised!(%{
        id: :parent,
        type: :supervisor,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
      })

    assert {:ok, _root, first} = Supervisor.start_child(parent, spec)
    assert :ok = Control.close(first)
    assert :ok = Supervisor.terminate_child(parent, Control)
    File.rm!(socket)
    assert {:ok, _restarted, inert} = Supervisor.restart_child(parent, Control)
    assert {:ok, %{phase: :retired, generation: generation}} = Control.status(inert)

    # Without a second binary the missing alias exercises an unavailable
    # daemon. The paired matrix also checks refusal against a real older build.
    if pristine = System.get_env("LIBTMUX_TEST_UNPATCHED_TMUX") do
      other =
        start_supervised!(Supervisor.child_spec({OwnedTmux, [executable: pristine]}, id: :other))

      File.ln_s!(OwnedTmux.info(other).socket, socket)

      assert {:error, %Error{kind: :unsupported_feature, certainty: :no_write} = error} =
               Control.reconnect(inert)

      assert Exception.message(error) =~ "verified control_backport_sha256"

      assert {"0\n", 0} =
               OwnedTmux.command(other, ["display-message", "-p", ~S"#{session_attached}"])

      File.rm!(socket)
    else
      assert {:error, %Error{certainty: :no_write, details: %{stage: :control_qualification}}} =
               Control.reconnect(inert)
    end

    assert {:ok, %{phase: :retired, generation: ^generation}} = Control.status(inert)
    File.ln_s!(original, socket)
    assert {:ok, reconnected} = Control.reconnect(inert)
    assert {:ok, %{phase: :ready, generation: next}} = Control.status(reconnected)
    assert next == generation + 1
    assert :ok = Control.close(reconnected)
  end

  @tag skip: @borrowed_control_skip
  test "losing the last reconnect caller cancels its qualification", %{directory: dir} do
    fixture = start_supervised!({OwnedTmux, []})
    info = OwnedTmux.info(fixture)
    socket = Path.join(dir, "cancel")
    File.ln_s!(info.socket, socket)

    server =
      Server.new(
        executable: TmuxPath.executable(),
        socket: socket,
        control_backport_sha256: TmuxPath.backport_sha256()
      )

    spec = Control.child_spec(server: server, session: {:existing, "$0"}, lane: :host_qualified)

    parent =
      start_supervised!(%{
        id: :parent,
        type: :supervisor,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
      })

    assert {:ok, _root, first} = Supervisor.start_child(parent, spec)
    assert :ok = Control.close(first)
    assert :ok = Supervisor.terminate_child(parent, Control)
    assert {:ok, _root, inert} = Supervisor.restart_child(parent, Control)
    observer = self()
    token = make_ref()

    :ok =
      :sys.install(
        inert.endpoint.manager,
        {token,
         fn
           nil, {:noreply, %{qualification: %Task{pid: worker}}}, _ ->
             send(observer, {token, worker})
             :seen

           seen, _event, _name ->
             seen
         end, nil},
        500
      )

    # Suspending our fixture stalls the one-shot identity reply. The rest of
    # the lifetime stays responsive while the reconnect caller goes away.
    pid = Integer.to_string(info.server_pid)
    assert {"", 0} = System.cmd("/bin/kill", ["-STOP", pid])

    try do
      {caller, ref} = spawn_monitor(fn -> Control.reconnect(inert, timeout: 5000) end)
      assert_receive {^token, worker}, 1000
      monitor = Process.monitor(worker)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 1000
      assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 1000
      assert {:ok, %{phase: :retired}} = Control.status(inert)
    after
      System.cmd("/bin/kill", ["-CONT", pid])
    end

    assert {:ok, resumed} = Control.reconnect(inert)
    assert :ok = Control.close(resumed)
  end
end
