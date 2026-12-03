defmodule CaptureRead do
  alias LibTmux.Control.ScopeFailure

  def timeout!(value) do
    case Integer.parse(value) do
      {ms, ""} when ms in 1..600_000 -> ms
      _ -> raise ArgumentError, "LIBTMUX_EXAMPLE_TIMEOUT_MS must be 1..600000"
    end
  end

  def step!(stage, run) do
    started = System.monotonic_time(:millisecond)

    case run.() do
      {:ok, value} ->
        value

      :ok ->
        :ok

      {:error, %ScopeFailure{primary: {:raise, kind, reason, stack}} = error} ->
        report(:cleanup, started, error.cleanup)
        :erlang.raise(kind, reason, stack)

      {:error, %ScopeFailure{cleanup: error}} ->
        report(:cleanup, started, error)
        raise error

      {:error, error} ->
        report(stage, started, error)
        raise error
    end
  end

  defp report(stage, started, error) do
    elapsed = System.monotonic_time(:millisecond) - started
    message = Exception.message(error)
    IO.puts(:stderr, "#{stage} after #{elapsed} ms: #{message}")
  end
end

alias LibTmux.{Codec, Command, Control, Format, Operation}
alias LibTmux.{Ref, Selection, Server, Snapshot}
alias LibTmux.Control.Request

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

timeout = System.get_env("LIBTMUX_EXAMPLE_TIMEOUT_MS", "5000")
timeout = CaptureRead.timeout!(timeout)

Server.with_owned([executable: tmux], fn server ->
  {:ok, %{value: %{id: session_id}}} =
    Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})

  {:ok, snapshot} = Server.snapshot(server)
  session = snapshot |> Snapshot.sessions() |> Selection.one!(id: session_id)
  window = Snapshot.related(snapshot, :session, session.id, :active_window)

  pane =
    snapshot
    |> Snapshot.panes()
    |> Selection.where(window_id: window.id)
    |> Selection.filter(& &1.active)
    |> Selection.one!()

  {:ok, target} = Ref.new(:pane, pane.id, snapshot.server_instance)
  escaped = [encoding: :escaped_v1]
  args = ["-p", "-t", pane.id, Format.field("pane_id")]
  command = Command.new("display-message", args)
  {:ok, %{stdout: stdout, cleanup: :retired}} = Server.run(server, command)
  {:ok, one_shot_id} = Codec.decode_field(stdout, :string, escaped)
  true = one_shot_id == pane.id

  options = [
    server: server,
    session: {:existing, session.id},
    lane: :host_qualified,
    timeout: timeout,
    cleanup_timeout: min(timeout, 950)
  ]

  read = fn control ->
    request = Request.field("pane_id", target)

    operation =
      CaptureRead.step!(:submit, fn ->
        Control.submit(control, request, timeout: timeout)
      end)

    result =
      CaptureRead.step!(:await, fn ->
        Operation.await(operation, timeout: timeout)
      end)

    %{outcome: :completed, certainty: :acknowledged} = result
    %{evidence: :command_reply, lines: [line]} = result
    {:ok, %{phase: :ready}} = Control.status(control)
    {:ok, %{result: %{outcome: :completed}}} = Operation.status(operation)
    {:ok, id} = Codec.decode_field(line <> "\n", :string, escaped)
    true = id == pane.id

    CaptureRead.step!(:close, fn ->
      Control.close(control, timeout: timeout)
    end)

    {:ok, %{phase: :retired, terminal: terminal}} = Control.status(control)
    %{reason: :closure_requested} = terminal
    {:ok, ^result} = Operation.result(operation)

    CaptureRead.step!(:forget, fn ->
      Operation.forget(operation, timeout: timeout)
    end)

    id
  end

  control_id =
    CaptureRead.step!(:connect, fn ->
      Control.with_connection(options, read)
    end)

  IO.puts(
    JSON.encode!(%{
      "session" => session.id,
      "window" => window.id,
      "pane" => pane.id,
      "oneShot" => one_shot_id,
      "control" => control_id,
      "connectionRetired" => true
    })
  )
end)
