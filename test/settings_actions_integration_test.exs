defmodule LibTmux.SettingsActionsIntegrationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Codec, Command, Error, Format, Hook, Option, Ref, Server, Snapshot}
  alias LibTmux.Test.TmuxPath

  @moduletag :integration
  @moduletag reason: "Changes and reads settings on owned tmux scopes"

  test "sets server, session, window and pane options and reads their scopes" do
    with_server(fn server, %{session: session, window: window, pane: pane} ->
      assert {:ok, %{exit_status: 0}} = Option.set(server, :server, "buffer-limit", "21")
      assert {:ok, {:value, "21"}} = Option.get(server, :server, "buffer-limit")
      assert {:ok, _} = Option.set(server, :global_session, "history-limit", "1234")
      assert {:ok, :unset} = Option.get(server, session, "history-limit")

      assert {:ok, {:value, "1234"}} =
               Option.get(server, session, "history-limit", mode: :effective)

      assert {:ok, _} = Option.set(server, session, "history-limit", "77")
      assert {:ok, {:value, "77"}} = Option.get(server, session, "history-limit")

      assert {:ok, {:value, "1234"}} =
               Option.get(server, session, "history-limit", mode: :inherited)

      format = {"status-format", 7}
      assert {:ok, _} = Option.set(server, session, format, "indexed status")
      assert {:ok, {:value, "indexed status"}} = Option.get(server, session, format)

      assert {:ok, _} = Option.set(server, :global_window, "allow-passthrough", "off")
      assert {:ok, _} = Option.set(server, window, "allow-passthrough", "on")
      assert {:ok, _} = Option.set(server, pane, "allow-passthrough", "off")
      assert {:ok, {:value, "off"}} = Option.get(server, pane, "allow-passthrough")

      assert {:ok, {:value, "on"}} =
               Option.get(server, pane, "allow-passthrough", mode: :inherited)
    end)
  end

  test "stores literal bytes and reads the native representation" do
    with_server(fn server, %{session: session, pane: pane} ->
      literal = ~S(#{pid} "$PATH";) <> "\n"
      assert {:ok, _} = Option.set(server, session, "@memo", literal)

      command = Command.new("display-message", ["-p", "-t", pane.id, Format.field("@memo")])
      assert {:ok, %{stdout: encoded}} = Server.run(server, command)
      assert {:ok, ^literal} = Codec.decode_field(encoded, :bytes, encoding: :escaped_v1)

      command = Command.new("show-options", ["-qv", "-t", session.id, "@memo"])
      assert {:ok, %{stdout: native}} = Server.run(server, command)
      assert {:ok, {:value, shown}} = Option.get(server, session, "@memo")
      assert shown <> "\n" == native

      assert {:ok, _} = Option.set(server, session, "@memo", "")
      assert {:ok, {:value, ""}} = Option.get(server, session, "@memo")

      assert {:error, %Error{kind: :invalid_scope, certainty: :no_write}} =
               Option.set(server, pane, "history-limit", "9000")

      stale = %{pane | server_instance: "expired"}

      assert {:error, %Error{kind: :stale_target, certainty: :no_write}} =
               Option.set(server, stale, "allow-passthrough", "on")
    end)
  end

  test "reads global values on a server without sessions" do
    Server.with_owned([executable: TmuxPath.executable()], fn server ->
      diagnostic = Command.new("display-message", ["-p", "option read"])
      assert {:ok, _} = Hook.set(server, :global_session, "after-show-options", diagnostic)
      assert {:ok, _} = Option.set(server, :global_session, "@memo", "")
      assert {:ok, {:value, ""}} = Option.get(server, :global_session, "@memo")
      assert {:ok, :unset} = Option.get(server, :global_session, "@missing")
    end)
  end

  test "sets and shows a named hook on an owned daemon" do
    with_server(fn server, %{pane: pane} ->
      command = Command.new("set-option", ["-g", "@hook-witness", "fired"])
      assert {:ok, _} = Hook.set(server, :global_session, "after-new-session", command)
      assert {:ok, %{stdout: output}} = Hook.show(server, :global_session, "after-new-session")
      assert output =~ "@hook-witness"

      assert {:error, %Error{kind: :invalid_scope, certainty: :no_write}} =
               Hook.set(server, pane, "after-new-session", command)

      assert {:error, %Error{kind: :not_found, certainty: :no_write}} =
               Hook.set(server, :global_session, "after-unknown", command)

      assert {:ok, _} = Hook.set(server, pane, "pane-title-changed", command)
      assert {:ok, %{stdout: pane_hook}} = Hook.show(server, pane, "pane-title-changed")
      assert pane_hook =~ "@hook-witness"

      Server.new_session!(server, "trigger", command: {:argv, ["/bin/cat"]})
      assert {:ok, {:value, "fired"}} = Option.get(server, :global_session, "@hook-witness")
    end)
  end

  test "a missing array index is distinct from a configured empty index" do
    with_server(fn server, %{session: session} ->
      {:ok, _} = Option.set(server, session, {"status-format", 7}, "")
      {:ok, _} = Option.set(server, session, {"status-format", 8}, "text\nstatus-format[9] false")
      assert {:ok, {:value, ""}} = Option.get(server, session, {"status-format", 7})
      assert {:ok, :unset} = Option.get(server, session, {"status-format", 9})
    end)
  end

  test "after-show-options output cannot become a configured or unset value" do
    with_server(fn server, %{session: session} ->
      diagnostic = Command.new("display-message", ["-p", "option read"])
      value = "first line\nsecond line"
      assert {:ok, _} = Option.set(server, session, "@memo", value)
      assert {:ok, {:value, ^value}} = Option.get(server, session, "@memo")
      assert {:ok, :unset} = Option.get(server, session, "@missing")
      signal = Command.new("wait-for", ["-S", "setting-read"])
      assert {:ok, _} = Hook.set(server, :global_session, "after-show-options", signal)
      assert {:ok, {:value, ^value}} = Option.get(server, session, "@memo")
      assert {:ok, _} = Hook.set(server, :global_session, "after-show-options", diagnostic)

      assert {:error,
              %Error{
                kind: :unqualified_hook,
                certainty: :observed,
                details: %{hook: "after-show-options"}
              }} =
               Option.get(server, session, "@memo")

      assert {:error,
              %Error{
                kind: :unqualified_hook,
                certainty: :observed,
                details: %{hook: "after-show-options"}
              }} =
               Option.get(server, session, "@missing")
    end)
  end

  test "after-show-options output cannot become evidence of an indexed value" do
    with_server(fn server, %{session: session} ->
      diagnostic = Command.new("display-message", ["-p", "status-format[7] ''"])

      hook =
        Command.new("if-shell", [
          "-F",
          ~S(#{==:#{hook_argument_0},status-format}),
          Command.render(diagnostic)
        ])

      assert {:ok, _} = Option.set(server, session, {"status-format", 8}, "present")
      assert {:ok, :unset} = Option.get(server, session, {"status-format", 7})
      assert {:ok, _} = Hook.set(server, session, "after-show-options", hook)

      assert {:error,
              %Error{
                kind: :unqualified_hook,
                certainty: :observed,
                details: %{hook: "after-show-options"}
              }} =
               Option.get(server, session, {"status-format", 7})
    end)
  end

  test "the second indexed option read checks a hook installed during the first read" do
    with_server(fn server, %{session: session} ->
      assert {:ok, _} = Option.set(server, session, {"status-format", 8}, "present")
      hook = ["-t", session.id, "after-show-options"]
      pause = "wait-for -S option-index-read ; wait-for option-index-release"
      assert {:ok, _} = Server.run(server, Command.new("set-hook", hook ++ [pause]))

      read = Task.async(fn -> Option.get(server, session, {"status-format", 7}) end)

      try do
        assert {:ok, _} = Server.run(server, Command.new("wait-for", ["option-index-read"]))

        diagnostic = Command.new("display-message", ["-p", "status-format[7] ''"])
        commands = "wait-for -S option-array-read ; " <> Command.render(diagnostic)
        assert {:ok, _} = Server.run(server, Command.new("set-hook", hook ++ [commands]))
      after
        assert {:ok, _} =
                 Server.run(server, Command.new("wait-for", ["-S", "option-index-release"]))
      end

      result = Task.await(read)
      assert {:ok, _} = Server.run(server, Command.new("wait-for", ["option-array-read"]))

      assert {:error, %Error{kind: :unqualified_hook, details: %{hook: "after-show-options"}}} =
               result
    end)
  end

  test "option reads return the native validation error when their command exceeds the frame limit" do
    with_server(fn server, %{session: session} ->
      assert {:ok, _} = Option.set(server, session, "@memo", "present")
      plain = Command.new("show-options", ["-t", session.id, "-qv", "--", "@memo"])
      pad = :binary.copy("x", 12_000)

      descriptor =
        Server.new(
          executable: server.executable,
          socket: server.socket,
          cwd: "/",
          env: %{"PAD_A" => pad, "PAD_B" => pad, "PAD_C" => ""}
        )

      assert {:ok, payload} = Server.prepare_command(descriptor, plain)
      remaining = 32_720 - byte_size(payload)
      padded = %{descriptor | env: Map.put(descriptor.env, "PAD_C", :binary.copy("x", remaining))}

      assert {:ok, %{stdout: "present\n"}} = Server.run(padded, plain)
      assert {:ok, _} = Server.run(padded, Server.probe_command(:daemon_identity))

      assert {:error,
              %Error{
                kind: :invalid_command,
                phase: :validation,
                certainty: :no_write,
                path: [:process, :frame]
              }} = Option.get(padded, session, "@memo")
    end)
  end

  test "a rejected option or hook cannot fire after-display-message during validation" do
    with_server(fn server, %{session: session} ->
      {:ok, _} =
        Server.run(
          server,
          Command.new("set-hook", [
            "-g",
            "after-display-message",
            "set-option -g @preflight fired"
          ])
        )

      assert {:error, %{certainty: :no_write}} =
               Option.set(server, session, "missing-option", "value")

      assert {:error, %{certainty: :no_write}} = Hook.show(server, session, "missing-hook")

      assert {:ok, %{stdout: ""}} =
               Server.run(server, Command.new("show-options", ["-gqv", "@preflight"]))
    end)
  end

  defp with_server(test) do
    Server.with_owned([executable: TmuxPath.executable()], fn server ->
      %{id: id} = Server.new_session!(server, "settings", command: {:argv, ["/bin/cat"]})
      snapshot = Server.snapshot!(server)
      {:ok, session} = Snapshot.fetch(snapshot, :session, id)
      [window] = Enum.to_list(Snapshot.windows(snapshot))
      [pane] = Enum.to_list(Snapshot.panes(snapshot))
      {:ok, session} = Ref.from_observation(session)
      {:ok, window} = Ref.from_observation(window)
      {:ok, pane} = Ref.from_observation(pane)
      test.(server, %{session: session, window: window, pane: pane})
    end)
  end
end
