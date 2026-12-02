defmodule LibTmuxMcp.StdioTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Command, Server}
  alias LibTmuxMcp.Message

  setup do
    name = "libtmux-mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), name)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: dir}
  end

  test "discovers tools and reads only from an authorized exact target", %{tmp_dir: tmp} do
    service(tmp, fn _server, client, path, config ->
      assert %{"result" => %{"tools" => tools}} =
               request(client, "tools/list", %{"_meta" => %{}})

      assert length(tools) == 8

      assert %{"error" => %{"code" => -32602}} =
               request(client, "tools/list", %{"cursor" => "unissued"})

      assert %{"servers" => [%{"id" => "sample", "allow_workspace_apply" => false}]} =
               tool(client, "list_servers", %{})

      assert %{"error" => "server_not_allowed"} =
               tool(client, "list_sessions", %{"server_id" => "unknown"})

      assert %{"items" => [%{"name" => "réview", "ref" => session}]} = sessions(client)

      assert %{"items" => [%{"ref" => pane}]} =
               tool(client, "list_panes", %{"server_id" => "sample", "session_ref" => session})

      assert pane["id"] == "%0"

      assert %{"encoding" => "utf8", "screen" => screen} =
               tool(client, "capture_pane", %{"server_id" => "sample", "pane_ref" => pane})

      assert is_binary(screen)

      unsigned = Map.delete(pane, "token")

      assert %{"error" => "invalid_reference"} =
               tool(client, "capture_pane", %{"server_id" => "sample", "pane_ref" => unsigned})

      stale = Map.put(pane, "server_instance", "old")

      assert %{"error" => "invalid_reference"} =
               tool(client, "capture_pane", %{"server_id" => "sample", "pane_ref" => stale})

      alias_config = put_in(config, ["servers", "alias"], config["servers"]["sample"])
      publish_config(path, alias_config)

      assert %{"error" => "invalid_reference"} =
               tool(client, "capture_pane", %{"server_id" => "alias", "pane_ref" => pane})

      with_client(path, fn restarted ->
        assert %{"error" => "invalid_reference"} =
                 tool(restarted, "capture_pane", %{"server_id" => "sample", "pane_ref" => pane})
      end)

      publish_config(path, %{config | "servers" => %{}, "workspaces" => %{}})
      assert %{"error" => "server_not_allowed"} = sessions(client)
    end)
  end

  test "an admitted workspace applies once under current permissions", %{tmp_dir: tmp} do
    service(tmp, fn _server, client, path, config ->
      args = %{"server_id" => "sample", "workspace_id" => "review"}

      assert %{"plan_id" => plan, "actions" => [%{"action" => "create"}]} =
               tool(client, "workspace_plan", args)

      apply_args = %{"server_id" => "sample", "plan_id" => plan}
      assert %{"error" => "mutation_not_allowed"} = tool(client, "workspace_apply", apply_args)
      publish_config(path, put_in(config, ["servers", "sample", "allow_workspace_apply"], true))

      manifest = config["workspaces"]["review"]["manifest"]
      approved = File.read!(manifest)
      File.write!(manifest, approved <> "\n")
      assert %{"error" => "plan_unavailable"} = tool(client, "workspace_apply", apply_args)
      File.write!(manifest, approved)

      request_id = System.unique_integer([:positive])
      send_call(client, request_id, "workspace_apply", apply_args)
      assert %{"operation_id" => ^plan, "state" => "admitted"} = read_tool(client, request_id)
      notify(client, "notifications/cancelled", %{"requestId" => request_id})

      result_args = %{"server_id" => "sample", "operation_id" => plan}
      result = wait_result(client, result_args, System.monotonic_time(:millisecond) + 5000)
      assert %{"operation_id" => ^plan, "state" => "completed", "journal" => [_ | _]} = result
      assert %{"error" => "already_admitted"} = tool(client, "workspace_apply", apply_args)

      assert %{"items" => items} = sessions(client)
      assert Enum.count(items, &(&1["name"] == "workspace")) == 1

      with_client(path, fn restarted ->
        assert %{"error" => "operation_unavailable"} =
                 tool(restarted, "operation_result", result_args)
      end)
    end)
  end

  test "bounded observation pages are bound to one authorized server", %{tmp_dir: tmp} do
    service(tmp, fn server, client, _path, _config ->
      for index <- 1..16 do
        Server.new_session!(server, "later-#{index}", command: {:argv, ["/bin/cat"]})
      end

      assert %{"items" => first, "next_cursor" => cursor} = sessions(client)
      assert length(first) == 16 and is_binary(cursor)
      args = %{"server_id" => "sample", "cursor" => cursor}
      assert %{"items" => [_], "next_cursor" => nil} = tool(client, "next_page", args)
      assert %{"error" => "cursor_unavailable"} = tool(client, "next_page", args)

      [cursor | _] =
        for _ <- 1..16 do
          assert %{"next_cursor" => fresh} = sessions(client)
          assert is_binary(fresh)
          fresh
        end

      assert %{"error" => "retention_limit"} = sessions(client)
      assert %{"items" => [_]} = tool(client, "next_page", %{args | "cursor" => cursor})
      assert %{"next_cursor" => fresh} = sessions(client)
      assert is_binary(fresh)
    end)
  end

  test "admission saturates and a cancelled request produces no delayed reply", %{tmp_dir: tmp} do
    service(tmp, fn server, client, _path, _config ->
      hook = Command.new("set-hook", ["-g", "after-list-sessions", "wait-for mcp-release"])
      assert {:ok, _} = Server.run(server, hook)

      for id <- 2..6, do: send_call(client, id, "list_sessions", %{"server_id" => "sample"})
      assert %{"error" => "busy"} = read_tool(client, 6)
      notify(client, "notifications/cancelled", %{"requestId" => 2})

      # The ping establishes that the cancellation reached the session before release.
      assert %{"result" => %{}} = request(client, "ping", %{})

      assert {:ok, _} =
               Server.run(server, Command.new("set-hook", ["-gu", "after-list-sessions"]))

      assert {:ok, _} = Server.run(server, Command.new("wait-for", ["-S", "mcp-release"]))

      replies = for _ <- 1..3, do: read_message(client)
      assert replies |> Enum.map(& &1["id"]) |> Enum.sort() == [3, 4, 5]
      assert Enum.all?(replies, &match?(%{"result" => %{"content" => [_]}}, &1))
      assert %{"result" => %{}} = request(client, "ping", %{})
    end)
  end

  test "an oversized partial frame retires STDIO", %{tmp_dir: tmp} do
    service(tmp, fn _server, client, _path, _config ->
      assert Port.command(client, String.duplicate("x", Message.max_frame() + 1))
      assert_receive {^client, {:exit_status, 1}}, 5000
    end)
  end

  defp service(tmp, test) do
    tmux = System.fetch_env!("LIBTMUX_TEST_TMUX")
    path = Path.join(tmp, "host.json")
    manifest = Path.join(tmp, "workspace.json")

    File.write!(
      manifest,
      JSON.encode!(%{
        version: 1,
        sessions: [%{name: "workspace", windows: [%{name: "main", argv: ["/bin/cat"], cwd: "/"}]}]
      })
    )

    Server.with_owned([executable: tmux], fn server ->
      Server.new_session!(server, "réview", command: {:argv, ["/bin/cat"]})

      config = %{
        "servers" => %{"sample" => %{"executable" => tmux, "socket" => server.socket}},
        "workspaces" => %{"review" => %{"server" => "sample", "manifest" => manifest}}
      }

      publish_config(path, config)
      with_client(path, &test.(server, &1, path, config))
    end)
  end

  defp publish_config(path, config) do
    temporary = path <> ".next"
    File.write!(temporary, JSON.encode!(config))
    File.rename!(temporary, path)
  end

  defp with_client(path, callback) do
    apps = [:libtmux_mcp, :libtmux_workspace, :libtmux]
    paths = Enum.flat_map(apps, &["-pa", Path.join(Application.app_dir(&1), "ebin")])
    args = paths ++ ["-e", "LibTmuxMcp.CLI.main()"]
    executable = System.find_executable("elixir")

    client =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        {:line, Message.max_frame()},
        {:args, args},
        {:env, [{~c"LIBTMUX_MCP_CONFIG", String.to_charlist(path)}]}
      ])

    try do
      assert %{"result" => %{"protocolVersion" => "2025-11-25"}} =
               request(client, "initialize", %{"protocolVersion" => "2025-06-18"})

      notify(client, "notifications/initialized", %{})
      callback.(client)
    after
      if Port.info(client), do: Port.close(client)
    end
  end

  defp sessions(client), do: tool(client, "list_sessions", %{"server_id" => "sample"})

  defp tool(client, name, arguments) do
    id = System.unique_integer([:positive])
    send_call(client, id, name, arguments)
    read_tool(client, id)
  end

  defp read_tool(client, id) do
    assert %{"id" => ^id, "result" => %{"content" => [%{"type" => "text", "text" => json}]}} =
             read_message(client)

    JSON.decode!(json)
  end

  defp send_call(client, id, name, arguments) do
    send_message(client, %{
      id: id,
      method: "tools/call",
      params: %{name: name, arguments: arguments}
    })
  end

  defp request(client, method, params) do
    id = System.unique_integer([:positive])
    send_message(client, %{id: id, method: method, params: params})
    assert %{"id" => ^id} = response = read_message(client)
    response
  end

  defp notify(client, method, params), do: send_message(client, %{method: method, params: params})

  defp send_message(client, message) do
    assert Port.command(client, [JSON.encode!(Map.put(message, :jsonrpc, "2.0")), "\n"])
  end

  defp read_message(client) do
    receive do
      {^client, {:data, {:eol, line}}} -> JSON.decode!(line)
      {^client, {:exit_status, status}} -> flunk("MCP server exited #{status}")
    after
      5000 -> flunk("MCP response deadline")
    end
  end

  defp wait_result(client, args, deadline) do
    case tool(client, "operation_result", args) do
      %{"state" => "running"} ->
        assert System.monotonic_time(:millisecond) < deadline
        Process.sleep(10)
        wait_result(client, args, deadline)

      result ->
        result
    end
  end
end
