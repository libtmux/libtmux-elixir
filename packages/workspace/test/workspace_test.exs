defmodule LibTmuxWorkspaceTest do
  use ExUnit.Case, async: true

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "workspace-" <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: dir}
  end

  alias LibTmux.{Command, Server}
  alias LibTmuxWorkspace, as: Workspace
  alias LibTmuxWorkspace.{CLI, Manifest, Plan}

  defp with_server(fun) do
    owned = System.fetch_env!("LIBTMUX_TEST_TMUX")

    {socket, result} =
      Server.with_owned([executable: owned], fn server -> {server.socket, fun.(server)} end)

    refute File.exists?(socket)
    result
  end

  defp document(names \\ ["one", "two"]) do
    windows = for name <- names, do: %{name: name, cwd: "/", argv: ["/bin/cat"]}

    {:ok, manifest} =
      Workspace.load(JSON.encode!(%{version: 1, sessions: [%{name: "work", windows: windows}]}))

    manifest
  end

  defp run(server, name, args), do: Server.run(server, Command.new(name, args))

  defp watch_display_message(server) do
    assert {:ok, _} =
             run(server, "set-environment", ["-g", "WORKSPACE_DISPLAY_WITNESS", "untouched"])

    assert {:ok, _} =
             run(server, "set-hook", [
               "-g",
               "after-display-message",
               "set-environment -g WORKSPACE_DISPLAY_WITNESS touched"
             ])
  end

  defp assert_display_message_unused(server) do
    assert {:ok, %{stdout: "WORKSPACE_DISPLAY_WITNESS=untouched\n"}} =
             run(server, "show-environment", ["-g", "WORKSPACE_DISPLAY_WITNESS"])
  end

  test "loads files up to the manifest limit and hashes the exact bytes", %{tmp_dir: dir} do
    path = Path.join(dir, "layout.json")
    size = 131_072

    bytes =
      ~S({"version":1,"sessions":[{"name":"work","windows":[{"name":"one","cwd":"/","argv":["/bin/cat"]}]}]})

    padded = bytes <> :binary.copy(" ", size - byte_size(bytes))
    digest = :crypto.hash(:sha256, padded)
    File.write!(path, padded)

    assert {:ok, %Manifest{sessions: [%{name: "work"}]} = manifest, ^digest} =
             Workspace.load_file(path)

    File.write!(path, bytes)
    assert {:ok, ^manifest, changed_digest} = Workspace.load_file(path)
    assert changed_digest == :crypto.hash(:sha256, bytes)
    refute digest == changed_digest

    File.write!(path, padded <> " ")

    assert {:error, %{kind: :resource_limit, certainty: :no_write}} =
             Workspace.load_file(path)

    File.write!(path, "")
    assert {:error, %{kind: :invalid_json, certainty: :no_write}} = Workspace.load_file(path)
  end

  test "the CLI rejects a directory before contacting tmux", %{tmp_dir: dir} do
    args = ["plan", dir, "--socket", Path.join(dir, "unused.sock"), "--tmux", "/unused-tmux"]

    assert {:error, %{error: :workspace_file_unavailable, certainty: :no_write}} =
             CLI.run(args)
  end

  test "plans an absent name without capturing the layout of unrelated sessions" do
    with_server(fn s ->
      Server.new_session!(s, "work-shadow", command: {:argv, ["/bin/cat"]})
      assert {:ok, _} = run(s, "set-environment", ["-g", "WORKSPACE_CAPTURE_TEST", "unread"])

      assert {:ok, _} =
               run(s, "set-hook", [
                 "-g",
                 "after-list-windows",
                 "set-environment -g WORKSPACE_CAPTURE_TEST read"
               ])

      assert {:ok, plan} = Workspace.plan(s, document(["one"]))
      assert [%{action: :create, existing: nil}] = Plan.describe(plan)

      assert {:ok, %{stdout: "WORKSPACE_CAPTURE_TEST=unread\n"}} =
               run(s, "show-environment", ["-g", "WORKSPACE_CAPTURE_TEST"])
    end)
  end

  test "requires a separate owner and digest to keep an existing session" do
    with_server(fn s ->
      doc = document(["one"])
      assert {:ok, plan} = Workspace.plan(s, doc)
      assert {:ok, [created]} = Workspace.apply(s, plan)

      assert {:ok, %{stdout: markers}} =
               run(s, "display-message", [
                 "-p",
                 "-t",
                 created.session_id <> ":",
                 ~S"#{LIBTMUX_WORKSPACE_OWNER} #{LIBTMUX_WORKSPACE_DIGEST}"
               ])

      for {key, value} <- [
            {"LIBTMUX_WORKSPACE_OWNER", String.trim_trailing(markers, "\n")},
            {"LIBTMUX_WORKSPACE_DIGEST", ""}
          ] do
        assert {:ok, _} = run(s, "set-environment", ["-t", created.session_id, key, value])
      end

      assert {:ok, plan} = Workspace.plan(s, doc)
      assert [%{action: :conflict, existing: id}] = Plan.describe(plan)
      assert id == created.session_id
    end)
  end

  test "plans without writes, applies once and compensates its exact unchanged layout" do
    with_server(fn s ->
      doc = document()
      watch_display_message(s)
      assert {:ok, plan} = Workspace.plan(s, doc)
      assert [%{action: :create, existing: nil}] = Plan.describe(plan)
      assert_display_message_unused(s)
      assert {:ok, %{stdout: ""}} = run(s, "list-sessions", ["-F", "ok"])
      assert {:ok, [a, b] = journal} = Workspace.apply(s, plan)
      assert [a.outcome, b.outcome] == [:acknowledged, :acknowledged]
      assert a.session_id == b.session_id
      assert a.pane_id != b.pane_id
      assert [Map.delete(a, :undo), Map.delete(b, :undo)] == Workspace.public_journal(journal)
      assert {:ok, converged} = Workspace.plan(s, doc)
      assert [%{action: :keep}] = Plan.describe(converged)
      assert {:ok, [%{outcome: :skipped}, %{outcome: :skipped}]} = Workspace.apply(s, converged)
      assert {:ok, [%{outcome: :acknowledged}]} = Workspace.compensate(s, journal)
      assert_display_message_unused(s)
      assert {:ok, %{stdout: ""}} = run(s, "list-sessions", ["-F", "ok"])
    end)
  end

  test "a competing client claiming an absent name stops the entire plan before mutation" do
    with_server(fn s ->
      assert {:ok, plan} = Workspace.plan(s, document())
      Server.new_session!(s, "work", command: {:argv, ["/bin/cat"]})

      assert {:error, %{kind: :workspace_changed}, [%{outcome: :skipped}, %{outcome: :skipped}]} =
               Workspace.apply(s, plan)
    end)
  end

  test "interleaved hook preserves acknowledged creation and refuses changed layout" do
    with_server(fn s ->
      assert {:ok, plan} = Workspace.plan(s, document())
      watch_display_message(s)

      hook = "rename-window adopted ; set-environment -g WORKSPACE_DISPLAY_WITNESS untouched"
      assert {:ok, _} = run(s, "set-hook", ["-g", "after-new-session", hook])

      assert {:error, %{kind: :workspace_changed}, [a, b] = journal} = Workspace.apply(s, plan)
      assert a.outcome == :acknowledged
      assert b.outcome == :skipped
      assert_display_message_unused(s)
      assert {:ok, [%{outcome: :skipped}]} = Workspace.compensate(s, journal)
      assert_display_message_unused(s)

      assert {:ok, %{stdout: "adopted\n"}} =
               run(s, "list-windows", ["-t", a.session_id, "-F", ~S"#{window_name}"])
    end)
  end

  test "a linked window, respawned pane, or foreign session at the same logical name survives compensation" do
    for change <- [:linked, :respawn, :renamed, :recreated] do
      with_server(fn s ->
        assert {:ok, plan} = Workspace.plan(s, document(["one"]))
        assert {:ok, [a] = journal} = Workspace.apply(s, plan)

        case change do
          :linked ->
            Server.new_session!(s, "other", command: {:argv, ["/bin/cat"]})
            assert {:ok, _} = run(s, "link-window", ["-s", a.window_id, "-t", "other:3"])

          :respawn ->
            assert {:ok, _} =
                     run(s, "respawn-pane", [
                       "-k",
                       "-t",
                       a.pane_id,
                       "--",
                       "/usr/bin/env",
                       "/bin/cat"
                     ])

          :renamed ->
            assert {:ok, _} = run(s, "rename-window", ["-t", a.window_id, "one:0:%0.0|/:!,"])

          :recreated ->
            assert {:ok, _} = run(s, "kill-session", ["-t", a.session_id])
            Server.new_session!(s, "work", command: {:argv, ["/bin/cat"]})
        end

        result = Workspace.compensate(s, journal)
        assert match?({:ok, [%{outcome: :skipped}]}, result) or match?({:error, _, _}, result)

        assert {:ok, %{stdout: "work\n"}} =
                 run(s, "display-message", ["-p", "-t", "=work:", ~S"#{session_name}"])
      end)
    end
  end

  test "a removed or replaced directory invalidates the plan before creating a session", %{
    tmp_dir: dir
  } do
    with_server(fn s ->
      path = Path.join(dir, "cwd")
      File.mkdir!(path)
      win = %{name: "logs", cwd: path, argv: ["/bin/cat"]}

      {:ok, doc} =
        Workspace.load(JSON.encode!(%{version: 1, sessions: [%{name: "work", windows: [win]}]}))

      {:ok, plan} = Workspace.plan(s, doc)
      File.rename!(path, path <> "-old")

      assert {:error, %{path: [:cwd], certainty: :no_write}, [%{outcome: :skipped}]} =
               Workspace.apply(s, plan)

      File.mkdir!(path)

      assert {:error, %{path: [:cwd], certainty: :no_write}, [%{outcome: :skipped}]} =
               Workspace.apply(s, plan)

      assert {:ok, %{stdout: ""}} = run(s, "list-sessions", ["-F", "ok"])
    end)
  end

  test "a plan and its receipt bind the original daemon even when another owns the same IDs" do
    with_server(fn original ->
      {:ok, plan} = Workspace.plan(original, document(["one"]))
      {:ok, receipt} = Workspace.apply(original, plan)

      with_server(fn other ->
        {:ok, own_plan} = Workspace.plan(other, document(["one"]))
        {:ok, _} = Workspace.apply(other, own_plan)
        assert {:error, %{kind: :workspace_changed}, [_]} = Workspace.apply(other, plan)
        assert {:error, %{kind: :workspace_changed}, []} = Workspace.compensate(other, receipt)

        assert {:ok, %{stdout: "work\n"}} =
                 run(other, "list-sessions", ["-F", ~S"#{session_name}"])
      end)
    end)
  end

  test "an acknowledged write whose reply was lost stays unknown and cannot be compensated", %{
    tmp_dir: dir
  } do
    with_server(fn owner ->
      tmux = System.fetch_env!("LIBTMUX_TEST_TMUX")
      shim = Path.join(dir, "tmux")
      # The real native command runs once. Only its acknowledgement is lost.
      File.write!(shim, """
      #!/bin/sh
      for arg do
        if [ "$arg" = if-shell ]; then
          "$REAL_TMUX" "$@" >/dev/null
          exit $?
        fi
      done
      exec "$REAL_TMUX" "$@"
      """)

      File.chmod!(shim, 0o700)
      s = Server.new(executable: shim, socket: owner.socket, env: %{"REAL_TMUX" => tmux})
      {:ok, plan} = Workspace.plan(s, document(["one"]))

      assert {:error, %{certainty: :unknown}, [%{outcome: :unknown}] = journal} =
               Workspace.apply(s, plan)

      assert {:ok, []} = Workspace.compensate(owner, journal)
      assert {:ok, %{stdout: "work\n"}} = run(owner, "list-sessions", ["-F", ~S"#{session_name}"])
    end)
  end

  test "window programs inherit the daemon environment with the manifest overlay", %{tmp_dir: dir} do
    with_server(fn server ->
      key = "WORKSPACE_INHERITED_ENV"
      assert {:ok, _} = run(server, "set-environment", ["-g", key, "daemon"])
      assert {:ok, _} = run(server, "set-option", ["-g", "update-environment[0]", key])

      client =
        Server.new(executable: server.executable, socket: server.socket, env: %{key => "client"})

      program = ~S'''
      printf '%s' "$WORKSPACE_INHERITED_ENV" > "$1" && "$2" -N -S "$3" wait-for -S "$4"
      exec /bin/cat
      '''

      cases = [{"inherited", %{}, "daemon"}, {"overridden", %{key => "window"}, "window"}]

      windows =
        for {name, env, _} <- cases do
          %{
            name: name,
            cwd: dir,
            env: env,
            argv: [
              "/bin/sh",
              "-c",
              program,
              "workspace-env",
              Path.join(dir, name),
              server.executable,
              server.socket,
              name
            ]
          }
        end

      bytes = JSON.encode!(%{version: 1, sessions: [%{name: "work", windows: windows}]})
      assert {:ok, doc} = Workspace.load(bytes)
      assert {:ok, plan} = Workspace.plan(client, doc)
      assert {:ok, [_, _]} = Workspace.apply(client, plan)

      for {name, _, expected} <- cases do
        assert {:ok, _} = run(server, "wait-for", [name])
        assert File.read!(Path.join(dir, name)) == expected
      end
    end)
  end

  test "argv, cwd and environment survive native command parsing", %{tmp_dir: dir} do
    with_server(fn s ->
      root = Path.join(dir, "cwd#,{;} $")
      File.mkdir!(root)
      file = Path.join(root, "result")
      literal = "newline\n#{<<35>>}{pane_id}; '$0' \\\\"

      program =
        ~S'printf "%s\0%s\0%s" "$PWD" "$VALUE" "$1" > "$2.tmp" && mv -- "$2.tmp" "$2"; exec /bin/cat'

      window = %{
        name: "literal",
        cwd: root,
        env: %{VALUE: literal},
        argv: ["/bin/sh", "-c", program, "sh", literal, file]
      }

      {:ok, doc} =
        Workspace.load(
          JSON.encode!(%{version: 1, sessions: [%{name: "work", windows: [window]}]})
        )

      assert {:ok, plan} = Workspace.plan(s, doc)
      assert {:ok, [_]} = Workspace.apply(s, plan)
      for _ <- 1..100, not File.exists?(file), do: Process.sleep(10)
      assert File.read!(file) == Enum.join([root, literal, literal], <<0>>)
    end)
  end
end
