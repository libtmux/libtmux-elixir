defmodule LibTmux.CapabilitiesIntegrationTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Capabilities, Command, Control, Error, ProcessIdentity, ReleaseMap, Server}
  alias LibTmux.Test.{CapabilityClient, Child}

  @moduletag :integration
  @moduletag reason:
               "Checks actual daemon releases, qualified epochs and owned native probe retirement"
  @profiles JSON.decode!(File.read!(Path.expand("../priv/tmux/capabilities.json", __DIR__)))[
              "profiles"
            ]

  defp executable do
    System.get_env("LIBTMUX_TMUX") || System.find_executable("tmux") ||
      raise "capability integration requires tmux"
  end

  defp version do
    {"tmux " <> version, 0} = System.cmd(executable(), ["-V"])
    String.trim(version)
  end

  # Each probe starts the escript in a fresh VM. These cases check the reply.
  defp fixture_timeout(probes), do: 1_000 + probes * Child.deadline(0)

  defp client(server) do
    case System.get_env("LIBTMUX_CAP_CLIENT") do
      nil -> server
      executable -> %{server | executable: executable}
    end
  end

  defp error_hooks(version) do
    case ReleaseMap.lookup(version, {:hook, "command-error"}) do
      {:ok, %{name: name}} -> [name]
      {:error, _} -> []
    end
  end

  defp output!(server, name, args) do
    {:ok, %{stdout: output}} = Server.run(server, Command.new(name, args))
    output
  end

  defp observed(result, expected) do
    if Map.has_key?(@profiles, expected) do
      assert {:ok, report} = result
      assert report.daemon_version == expected
      report
    else
      assert {:error, %Error{kind: :unsupported_version}} = result
      nil
    end
  end

  defp assert_pane_exit_reporting(report, daemon_pid) do
    assert %{state: state, since: since, evidence: evidence} = report.pane_exit_reporting
    {:ok, actual} = Capabilities.parse_release(report.daemon_version)
    {:ok, floor} = Capabilities.parse_release(since)

    if actual >= floor do
      assert {state, evidence} == {:qualified, :upstream_release}
    else
      exe = "/proc/#{daemon_pid}/exe"

      with readelf when is_binary(readelf) <- System.find_executable("readelf"),
           {phdrs, 0} <- System.cmd(readelf, ["-lW", exe], stderr_to_stdout: true),
           true <- String.contains?(phdrs, "INTERP"),
           {dynamic, 0} <- System.cmd(readelf, ["-dW", exe], stderr_to_stdout: true) do
        needed =
          Regex.scan(~r/\(NEEDED\)\s+Shared library: \[([^\]]+)\]/, dynamic,
            capture: :all_but_first
          )
          |> List.flatten()

        utempter? =
          Enum.any?(needed, fn entry ->
            name = Path.basename(entry)
            name == "libutempter.so" or String.starts_with?(name, "libutempter.so.")
          end)

        if utempter?,
          do: assert({state, evidence} == {:unverified, :utempter_linked}),
          else: assert({state, evidence} == {:qualified, :unlinked_build})
      else
        false ->
          assert {state, evidence} == {:unverified, :static_executable}

        nil ->
          assert {state, evidence} in [
                   {:qualified, :unlinked_build},
                   {:unverified, :utempter_linked},
                   {:unverified, :static_executable},
                   {:unverified, :unreadable_executable}
                 ]

        _error ->
          assert {state, evidence} == {:unverified, :unreadable_executable}
      end
    end
  end

  test "one-shot discovery observes the actual daemon without hooks or persistent resources" do
    expected = version()

    directory =
      Server.with_owned([executable: executable()], fn original ->
        server = client(original)
        pid = server |> output!("display-message", ["-p", ~S"#{pid}"]) |> String.trim()
        {:ok, instance} = ProcessIdentity.read(String.to_integer(pid))
        output!(server, "set-option", ["-s", "@capability-hook", "untouched"])

        hooks = ["after-display-message" | error_hooks(expected)]

        for hook <- hooks do
          output!(server, "set-hook", [
            "-g",
            hook,
            "set-option -s @capability-hook ran"
          ])
        end

        if report = observed(Server.capabilities(server), expected) do
          assert report.server_instance == instance
          assert report.source == :one_shot
          assert report.epoch == nil
          assert report.features["event-wait"].scope == :tmux_primitive
          assert_pane_exit_reporting(report, String.to_integer(pid))

          if Capabilities.supports?(report, "event-wait") do
            assert {:ok, _} = Capabilities.require(report, "event-wait")
            assert output!(server, "wait-for", ["-E", "-l", "pane-created"]) == ""
          else
            assert {:error, %Error{kind: :unsupported_feature, certainty: :no_write}} =
                     Capabilities.require(report, "event-wait")
          end
        end

        assert output!(server, "show-options", ["-sv", "@capability-hook"]) == "untouched\n"
        assert output!(server, "list-sessions", []) == ""
        Path.dirname(original.socket)
      end)

    refute File.exists?(directory)
  end

  test "a missing daemon is not started by discovery" do
    directory =
      Path.join(System.tmp_dir!(), "libtmux-elixir-cap-#{System.unique_integer([:positive])}")

    File.mkdir!(directory)
    File.chmod!(directory, 0o700)

    try do
      server = Server.new(executable: executable(), socket: Path.join(directory, "missing.sock"))
      assert {:error, %Error{}} = Server.capabilities(server)
      assert File.ls!(directory) == []
    after
      File.rmdir!(directory)
    end
  end

  test "one-shot discovery can retain the answering daemon's native command inventory" do
    Server.with_owned([executable: executable()], fn server ->
      assert {:ok, report} = Server.capabilities(server, native_commands: true)
      assert report.daemon_version == version()

      [pid, started] =
        server
        |> output!("list-commands", ["-F", ~S"#{pid},#{start_time}", "list-sessions"])
        |> String.trim()
        |> String.split(",")
        |> Enum.map(&String.to_integer/1)

      assert %{pid: ^pid, started: ^started, instance: instance} = report.daemon_witness
      assert instance == report.server_instance
      assert Capabilities.same_daemon?(report.daemon_witness)

      assert {:ok, %{name: "split-window", alias: "splitw", usage: usage}} =
               apply(Capabilities, :command, [report, "split-window"])

      assert usage =~ "target-pane"

      assert {:error, %{kind: :unknown_native_command}} =
               apply(Capabilities, :command, [report, "example-nonexistent-command"])

      assert {:ok, ordinary} = Server.capabilities(server)
      assert ordinary.server_instance == report.server_instance

      assert {:error, %{kind: :native_commands_unobserved}} =
               apply(Capabilities, :command, [ordinary, "split-window"])
    end)
  end

  test "native inventory rejects duplicate command rows and a different daemon witness" do
    Server.with_owned([executable: executable()], fn server ->
      [pid, started] =
        server
        |> output!("list-commands", ["-F", ~S"#{pid},#{start_time}", "list-sessions"])
        |> String.trim()
        |> String.split(",")

      for mode <- ["inventory-duplicate", "inventory-changed"] do
        path = Path.join(Path.dirname(server.socket), mode)
        client = CapabilityClient.build(path, %{pid: pid, started: started, mode: mode})

        assert {:error, %Error{kind: :invalid_capability_reply}} =
                 Server.capabilities(%{server | executable: client},
                   native_commands: true,
                   timeout: fixture_timeout(3)
                 )
      end
    end)
  end

  test "one-shot discovery avoids aliased commands and configured after-hooks" do
    expected = version()

    Server.with_owned([executable: executable()], fn server ->
      {:ok, _session} =
        Server.new_session(server, "capability-hooks", command: {:argv, ["/bin/cat"]})

      for name <- ~w(hook alias) do
        output!(server, "set-option", ["-s", "@capability-#{name}", "untouched"])
      end

      hooks = ~w(after-display-message after-show-options) ++ error_hooks(expected)

      for hook <- hooks do
        output!(server, "set-hook", ["-g", hook, "set-option -s @capability-hook ran"])
      end

      for {name, index} <- Enum.with_index(~w(run-shell if-shell display-message), 100) do
        output!(server, "set-option", [
          "-s",
          "command-alias[#{index}]",
          "#{name}=set-option -s @capability-alias ran ; #{name}"
        ])
      end

      result = Server.capabilities(server)

      assert output!(server, "list-commands", [
               "-F",
               ~S"#{@capability-hook},#{@capability-alias}",
               "list-sessions"
             ]) == "untouched,untouched\n"

      observed(result, expected)
    end)
  end

  @tag :capability_epoch
  test "control discovery preserves its accepted epoch and refuses after replacement" do
    expected = version()

    Server.with_owned([executable: executable()], fn original ->
      server = client(original)

      {:ok, %{value: %{id: id}}} =
        Server.new_session(server, "capabilities", command: {:argv, ["/bin/cat"]})

      assert {:ok, :checked} =
               Control.with_connection(
                 [server: server, session: {:existing, id}, lane: :host_qualified],
                 fn control ->
                   {:ok, status} = Control.status(control)

                   if report = observed(Control.capabilities(control), expected) do
                     assert report.server_instance == status.instance
                     assert report.epoch == status.epoch
                     assert report.source == :control
                     assert report.pane_exit_reporting == nil
                   end

                   assert :ok = Control.close(control)

                   assert {:error, %Error{kind: :stale_connection}} =
                            Control.capabilities(control)

                   assert {:ok, replacement} = Control.reconnect(control)

                   assert {:error, %Error{kind: :stale_connection}} =
                            Control.capabilities(control)

                   if report = observed(Control.capabilities(replacement), expected) do
                     assert report.server_instance == status.instance
                     assert report.epoch != status.epoch
                   end

                   :checked
                 end
               )
    end)
  end

  @tag :capability_evidence
  test "counterfeit CLI replies cannot pass malformed or inconsistent evidence" do
    Server.with_owned([executable: executable()], fn server ->
      [pid, started] =
        server
        |> output!("list-commands", ["-F", ~S"#{pid},#{start_time}", "list-sessions"])
        |> String.trim()
        |> String.split(",")

      for {mode, kind} <- [
            {"valid", nil},
            {"duplicate", :invalid_capability_reply},
            {"truncated", :invalid_capability_reply},
            {"diagnostic", :invalid_capability_reply},
            {"invalid-pid", :invalid_capability_reply},
            {"changed", :stale_server},
            {"unknown", :unsupported_version}
          ] do
        path = Path.join(Path.dirname(server.socket), "capability-client-#{mode}")
        executable = CapabilityClient.build(path, %{pid: pid, started: started, mode: mode})

        result =
          Server.capabilities(%{server | executable: executable}, timeout: fixture_timeout(2))

        if kind do
          assert {:error, %Error{kind: ^kind} = error} = result

          if kind == :invalid_capability_reply,
            do: assert(error.details.command_result.cleanup == :retired)
        else
          assert {:ok, %{daemon_version: "3.8"}} = result
        end
      end
    end)
  end
end
