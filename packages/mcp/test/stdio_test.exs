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

      assert length(tools) == 18

      for t <- tools do
        assert %{
                 "readOnlyHint" => ro,
                 "destructiveHint" => dest,
                 "idempotentHint" => idem,
                 "openWorldHint" => open
               } = t["annotations"]

        assert is_boolean(ro) and is_boolean(dest) and is_boolean(idem) and open == false
      end

      ann = Map.new(tools, fn t -> {t["name"], t["annotations"]} end)

      for non_idem <- ~w(next_page pane_stream_open observation_open workspace_plan) do
        assert ann[non_idem]["idempotentHint"] == false, "#{non_idem} must not be idempotent"
      end

      for pure_read <-
            ~w(list_servers list_sessions list_panes query_entities capture_pane buffer_list buffer_get) do
        assert ann[pure_read]["idempotentHint"] == true, "#{pure_read} must be idempotent"
      end

      descriptions = Map.new(tools, fn tool -> {tool["name"], tool["description"]} end)

      for {name, fields} <- [
            {"list_sessions", ["ref", "next_cursor"]},
            {"list_panes", ["ref", "next_cursor", "omitted_fields"]},
            {"next_page", ["next_cursor", "null"]},
            {"capture_pane", ["screen", "encoding"]},
            {"pane_stream_open", ["stream_id", "sequence"]},
            {"pane_stream_read", ["after_sequence", "sample", "gap"]},
            {"workspace_apply", ["operation_id", "operation_result"]},
            {"operation_result", ["state", "certainty", "journal_error"]}
          ],
          field <- fields do
        assert descriptions[name] =~ field, "#{name} discovery does not explain #{field}"
      end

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

  test "an oversized journal leaves a readable outcome on every poll", %{tmp_dir: tmp} do
    service(tmp, fn server, client, path, config ->
      sessions =
        for {indices, group} <- 1..347 |> Enum.chunk_every(32) |> Enum.with_index(1) do
          windows =
            for index <- indices do
              name = String.pad_trailing("window-#{index}", 64, "w")
              %{name: name, argv: ["/bin/cat"], cwd: "/"}
            end

          %{name: String.pad_trailing("group-#{group}", 64, "s"), windows: windows}
        end

      [first | _] = sessions
      Server.new_session!(server, first.name, command: {:argv, ["/bin/cat"]})
      manifest = config["workspaces"]["review"]["manifest"]
      File.write!(manifest, JSON.encode!(%{version: 1, sessions: sessions}))
      publish_config(path, put_in(config, ["servers", "sample", "allow_workspace_apply"], true))

      plan_args = %{"server_id" => "sample", "workspace_id" => "review"}

      assert %{"plan_id" => plan, "actions" => [%{"action" => "conflict"} | _]} =
               tool(client, "workspace_plan", plan_args)

      assert %{"operation_id" => ^plan, "state" => "admitted"} =
               tool(client, "workspace_apply", %{"server_id" => "sample", "plan_id" => plan})

      args = %{"server_id" => "sample", "operation_id" => plan}
      settled = wait_result(client, args, System.monotonic_time(:millisecond) + 5000)
      assert settled["state"] == "failed"

      expected = %{
        "operation_id" => plan,
        "state" => "failed",
        "error" => "workspace_changed",
        "phase" => "validation",
        "certainty" => "no_write",
        "journal_error" => "result_limit",
        "hint" => "Inspect phase and certainty before retrying."
      }

      # A valid ID can take six JSON bytes per decoded byte.
      request_id = :binary.copy(<<0>>, 128)
      send_call(client, request_id, "operation_result", args)
      assert read_tool(client, request_id) == expected
      assert settled == expected
    end)
  end

  test "bounded observation pages are bound to one authorized server", %{tmp_dir: tmp} do
    service(tmp, fn server, client, path, config ->
      publish_config(path, put_in(config, ["servers", "sample", "allow_pane_streams"], true))
      pane = exact_pane(client)

      for index <- 1..16 do
        Server.new_session!(server, "later-#{index}", command: {:argv, ["/bin/cat"]})
      end

      assert %{"items" => first, "next_cursor" => cursor} = sessions(client)
      assert length(first) == 16 and is_binary(cursor)
      args = %{"server_id" => "sample", "cursor" => cursor}
      assert %{"items" => [_], "next_cursor" => nil} = tool(client, "next_page", args)
      assert %{"error" => "cursor_unavailable"} = tool(client, "next_page", args)

      [cursor | _] =
        for _ <- 1..15 do
          assert %{"next_cursor" => fresh} = sessions(client)
          assert is_binary(fresh)
          fresh
        end

      open = %{"server_id" => "sample", "pane_ref" => pane}
      assert %{"stream_id" => stream} = tool(client, "pane_stream_open", open)
      assert %{"error" => "retention_limit"} = tool(client, "pane_stream_open", open)
      assert %{"error" => "retention_limit"} = sessions(client)
      assert %{"items" => [_]} = tool(client, "next_page", %{args | "cursor" => cursor})
      assert %{"next_cursor" => fresh} = sessions(client)
      assert is_binary(fresh)

      assert %{"state" => "closed"} =
               tool(client, "pane_stream_close", %{"server_id" => "sample", "stream_id" => stream})

      assert %{"stream_id" => another} = tool(client, "pane_stream_open", open)
      refute another == stream
    end)
  end

  test "pane pages fit the response limit and preserve ordered rows", %{tmp_dir: tmp} do
    service(tmp, fn server, client, path, config ->
      assert %{"items" => [%{"ref" => session}]} = sessions(client)
      args = %{"server_id" => "sample", "session_ref" => session}
      assert %{"items" => [%{"ref" => %{"id" => original}}]} = tool(client, "list_panes", args)

      title = String.duplicate(~s("), 1024)
      oversized_title = String.duplicate("x", 1025)
      target = session["id"] <> ":"

      created =
        for index <- 1..32 do
          window =
            Command.new("new-window", ["-d", "-P", "-F", ~S"#{pane_id}", "-t", target, "/bin/cat"])

          assert {:ok, %{stdout: output}} = Server.run(server, window)
          pane = String.trim_trailing(output, "\n")

          if index >= 16 do
            text = if index == 32, do: oversized_title, else: title

            assert {:ok, _} =
                     Server.run(server, Command.new("select-pane", ["-t", pane, "-T", text]))
          end

          pane
        end

      assert %{"items" => first, "next_cursor" => cursor} = tool(client, "list_panes", args)
      assert length(first) == 16
      assert is_binary(cursor)

      publish_config(path, put_in(config, ["servers", "alias"], config["servers"]["sample"]))

      assert %{"error" => "cursor_unavailable"} =
               tool(client, "next_page", %{"server_id" => "alias", "cursor" => cursor})

      continuation = %{"server_id" => "sample", "cursor" => cursor}
      request_id = :binary.copy(<<0>>, 128)
      send_call(client, request_id, "next_page", continuation)
      assert %{"items" => middle, "next_cursor" => next} = read_tool(client, request_id)
      assert length(middle) in 1..15
      assert is_binary(next)
      assert %{"error" => "cursor_unavailable"} = tool(client, "next_page", continuation)

      last_args = %{continuation | "cursor" => next}
      assert %{"items" => last, "next_cursor" => nil} = tool(client, "next_page", last_args)
      assert %{"error" => "cursor_unavailable"} = tool(client, "next_page", last_args)

      assert Enum.map(first ++ middle ++ last, & &1["ref"]["id"]) == [original | created]
      assert Enum.map(Enum.take(middle ++ last, 16), & &1["title"]) == List.duplicate(title, 16)
      assert %{"title" => nil, "omitted_fields" => ["title"]} = List.last(last)
    end)
  end

  test "a cancelled stream read records its observed sample and close fences a late read", %{
    tmp_dir: tmp
  } do
    service(tmp, fn server, client, path, config ->
      publish_config(path, put_in(config, ["servers", "sample", "allow_pane_streams"], true))
      pane = exact_pane(client)
      read = open_stream(client, pane)

      put_text(server, pane, "CANCELLED_SAMPLE")
      expect_screen(server, pane, "CANCELLED_SAMPLE")
      gated_read(server, client, read, 71, "mcp-cancelled")

      assert %{"error" => "busy"} = tool(client, "pane_stream_read", read)
      notify(client, "notifications/cancelled", %{"requestId" => 71})
      assert %{"result" => %{}} = request(client, "ping", %{})

      release_capture_hook(server)
      put_text(server, pane, "AFTER_CANCEL")
      expect_screen(server, pane, "AFTER_CANCEL")
      release_read(server, "mcp-cancelled")

      assert %{
               "sequence" => 3,
               "sample" => %{"screen" => screen},
               "gap" => %{"first" => 2, "last" => 2}
             } = wait_sample(client, read, 3)

      assert screen =~ "AFTER_CANCEL"

      current = %{read | "after_sequence" => 3}
      gated_read(server, client, current, 72, "mcp-closed")

      assert %{"state" => "closed", "read_in_flight" => true} =
               tool(client, "pane_stream_close", Map.delete(read, "after_sequence"))

      release_capture_hook(server)
      release_read(server, "mcp-closed")
      assert %{"error" => "stream_unavailable"} = read_tool(client, 72)
      assert %{"error" => "stream_unavailable"} = tool(client, "pane_stream_read", current)
      assert %{"stream_id" => _} = open_stream(client, pane)
    end)
  end

  test "a stream checks current authority, server binding and daemon incarnation", %{tmp_dir: tmp} do
    service(tmp, fn server, client, path, config ->
      socket = Path.join(tmp, "stream.sock")
      File.ln_s!(server.socket, socket)

      spec =
        config["servers"]["sample"]
        |> Map.merge(%{"socket" => socket, "allow_pane_streams" => true})

      approved = put_in(config, ["servers"], %{"sample" => spec, "other" => spec})
      publish_config(path, approved)

      pane = exact_pane(client)
      read = open_stream(client, pane)

      assert %{"error" => "stream_unavailable"} =
               tool(client, "pane_stream_read", %{read | "server_id" => "other"})

      publish_config(path, put_in(approved, ["servers", "sample", "allow_pane_streams"], false))
      assert %{"error" => "stream_not_allowed"} = tool(client, "pane_stream_read", read)

      Server.with_owned([executable: server.executable], fn replacement ->
        Server.new_session!(replacement, "replacement", command: {:argv, ["/bin/cat"]})
        rebound = put_in(approved, ["servers", "sample", "socket"], replacement.socket)
        publish_config(path, rebound)
        assert %{"error" => "stream_unavailable"} = tool(client, "pane_stream_read", read)

        publish_config(path, approved)
        File.ln_s!(replacement.socket, socket <> ".next")
        File.rename!(socket <> ".next", socket)

        assert %{"error" => "stream_lost", "cause" => "stale_target", "sequence" => 1} =
                 tool(client, "pane_stream_read", read)

        assert %{"error" => "stale_target"} =
                 tool(client, "pane_stream_open", %{"server_id" => "sample", "pane_ref" => pane})

        with_client(path, fn restarted ->
          assert %{"error" => "stream_unavailable"} = tool(restarted, "pane_stream_read", read)
        end)
      end)
    end)
  end

  test "an approved pane stream retains native samples and reports a skipped sequence", %{
    tmp_dir: tmp
  } do
    service(tmp, fn server, client, path, config ->
      pane = exact_pane(client)
      target = %{"server_id" => "sample", "pane_ref" => pane}

      assert %{"error" => "stream_not_allowed"} = tool(client, "pane_stream_open", target)

      approved = put_in(config, ["servers", "sample", "allow_pane_streams"], true)
      publish_config(path, approved)

      assert %{
               "stream_id" => stream,
               "sequence" => 1,
               "sample" => %{"encoding" => "utf8"},
               "gap" => nil
             } = tool(client, "pane_stream_open", target)

      read = %{"server_id" => "sample", "stream_id" => stream, "after_sequence" => 1}

      assert %{"sequence" => 1, "sample" => nil, "gap" => nil} =
               tool(client, "pane_stream_read", read)

      put_text(server, pane, "TRANSIENT_SCREEN")
      expect_screen(server, pane, "TRANSIENT_SCREEN")

      assert {:ok, _} =
               Server.run(server, Command.new("send-keys", ["-t", pane["id"], "C-u"]))

      expect_screen(server, pane, "TRANSIENT_SCREEN", false)

      assert %{"sequence" => 1, "sample" => nil, "gap" => nil} =
               tool(client, "pane_stream_read", read)

      put_text(server, pane, "SAMPLE_ONE")

      assert %{"sequence" => 2, "sample" => %{"screen" => first}, "gap" => nil} =
               wait_sample(client, read, 2)

      assert first =~ "SAMPLE_ONE"

      put_text(server, pane, "SAMPLE_TWO")

      assert %{"sequence" => 3, "sample" => %{"screen" => latest}, "gap" => nil} =
               wait_sample(client, %{read | "after_sequence" => 2}, 3)

      assert latest =~ "SAMPLE_TWO"

      assert %{
               "sequence" => 3,
               "sample" => %{"screen" => ^latest},
               "gap" => %{"first" => 2, "last" => 2}
             } =
               tool(client, "pane_stream_read", read)

      assert %{"error" => "stream_cursor_invalid"} =
               tool(client, "pane_stream_read", %{read | "after_sequence" => 4})

      close = Map.delete(read, "after_sequence")

      assert %{"state" => "closed", "read_in_flight" => false} =
               tool(client, "pane_stream_close", close)

      assert %{"error" => "stream_unavailable"} = tool(client, "pane_stream_read", read)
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
      assert %{"result" => %{"protocolVersion" => "2025-11-25", "instructions" => instructions}} =
               request(client, "initialize", %{"protocolVersion" => "2025-06-18"})

      assert instructions =~ "result.content[0].text"
      assert instructions =~ "result.isError"

      notify(client, "notifications/initialized", %{})
      callback.(client)
    after
      if Port.info(client), do: Port.close(client)
    end
  end

  defp sessions(client), do: tool(client, "list_sessions", %{"server_id" => "sample"})

  defp exact_pane(client) do
    assert %{"items" => [%{"ref" => session} | _]} = sessions(client)

    assert %{"items" => [%{"ref" => pane} | _]} =
             tool(client, "list_panes", %{"server_id" => "sample", "session_ref" => session})

    pane
  end

  defp put_text(server, pane, literal) do
    assert {:ok, _} =
             Server.run(server, Command.new("send-keys", ["-l", "-t", pane["id"], literal]))
  end

  defp open_stream(client, pane) do
    assert %{"stream_id" => stream, "sequence" => 1} =
             tool(client, "pane_stream_open", %{"server_id" => "sample", "pane_ref" => pane})

    %{"server_id" => "sample", "stream_id" => stream, "after_sequence" => 1}
  end

  defp expect_screen(server, pane, text, present \\ true) do
    deadline = System.monotonic_time(:millisecond) + 2000
    expect_screen(server, pane["id"], text, present, deadline)
  end

  defp expect_screen(server, pane, text, present, deadline) do
    assert {:ok, %{stdout: screen}} =
             Server.run(server, Command.new("capture-pane", ["-p", "-t", pane]))

    unless String.contains?(screen, text) == present do
      assert System.monotonic_time(:millisecond) < deadline, "pane did not reach expected screen"
      Process.sleep(10)
      expect_screen(server, pane, text, present, deadline)
    end
  end

  defp gated_read(server, client, read, id, channel) do
    hook = "wait-for -S #{channel}-seen ; wait-for #{channel}-release"

    assert {:ok, _} =
             Server.run(server, Command.new("set-hook", ["-g", "after-capture-pane", hook]))

    send_call(client, id, "pane_stream_read", read)

    assert {:ok, _} =
             Server.run(server, Command.new("wait-for", [channel <> "-seen"]), timeout: 2000)
  end

  defp release_capture_hook(server) do
    assert {:ok, _} = Server.run(server, Command.new("set-hook", ["-gu", "after-capture-pane"]))
  end

  defp release_read(server, channel) do
    assert {:ok, _} = Server.run(server, Command.new("wait-for", ["-S", channel <> "-release"]))
  end

  defp wait_sample(client, read, sequence, timeout \\ 2000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    read_sample(client, read, sequence, deadline)
  end

  defp read_sample(client, read, sequence, deadline) do
    case tool(client, "pane_stream_read", read) do
      %{"sequence" => ^sequence} = result ->
        result

      %{"sequence" => earlier} when earlier < sequence ->
        retry_sample(client, read, sequence, deadline)

      %{"error" => "busy"} ->
        retry_sample(client, read, sequence, deadline)

      result ->
        flunk("unexpected sample: #{inspect(result)}")
    end
  end

  defp retry_sample(client, read, sequence, deadline) do
    assert System.monotonic_time(:millisecond) < deadline, "pane sample did not advance"
    Process.sleep(10)
    read_sample(client, read, sequence, deadline)
  end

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

  test "query_entities, buffer tools, and observation tools enforce permissions and bounds", %{
    tmp_dir: tmp
  } do
    service(tmp, fn server, client, path, config ->
      # Projected query over panes with explicit fields and 1 command.
      assert %{
               "entity" => "pane",
               "commands" => 1,
               "items" => [%{"id" => "%0", "width" => "unloaded"}]
             } =
               tool(client, "query_entities", %{
                 "server_id" => "sample",
                 "entity" => "pane",
                 "fields" => ["id", "active"]
               })

      # Portable Filter wire JSON works; unknown field fails with hint.
      assert %{"entity" => "pane", "items" => [%{"id" => "%0"}]} =
               tool(client, "query_entities", %{
                 "server_id" => "sample",
                 "entity" => "pane",
                 "fields" => ["id", "active"],
                 "filter" => %{"version" => 1, "entity" => "pane", "where" => %{"active" => true}}
               })

      assert %{"error" => "invalid_tool_or_arguments", "hint" => hint} =
               tool(client, "query_entities", %{
                 "server_id" => "sample",
                 "entity" => "pane",
                 "fields" => ["not_a_field"]
               })

      assert is_binary(hint) and hint != ""

      # buffer_set denied until allow_workspace_apply is enabled.
      assert %{"error" => "mutation_not_allowed", "hint" => _} =
               tool(client, "buffer_set", %{
                 "server_id" => "sample",
                 "name" => "mcp-buf",
                 "data" => "hello-buffer"
               })

      # observation_open denied until allow_pane_streams is enabled.
      assert %{"items" => [%{"ref" => session}]} = sessions(client)

      assert %{"error" => "stream_not_allowed", "hint" => _} =
               tool(client, "observation_open", %{
                 "server_id" => "sample",
                 "session_ref" => session
               })

      updated =
        config
        |> put_in(["servers", "sample", "allow_workspace_apply"], true)
        |> put_in(["servers", "sample", "allow_pane_streams"], true)

      publish_config(path, updated)

      # Invalid buffer name (tab/newline) and empty payload are rejected.
      assert %{"error" => "invalid_tool_or_arguments"} =
               tool(client, "buffer_set", %{
                 "server_id" => "sample",
                 "name" => "bad\tname",
                 "data" => "x"
               })

      assert %{"error" => "invalid_tool_or_arguments"} =
               tool(client, "buffer_set", %{
                 "server_id" => "sample",
                 "name" => "empty-buf",
                 "data" => ""
               })

      assert %{"state" => "stored", "name" => "mcp-buf", "size" => 12} =
               tool(client, "buffer_set", %{
                 "server_id" => "sample",
                 "name" => "mcp-buf",
                 "data" => "hello-buffer"
               })

      assert %{"buffers" => [%{"name" => "mcp-buf", "size" => 12}], "truncated" => false} =
               tool(client, "buffer_list", %{"server_id" => "sample"})

      assert %{"encoding" => "utf8", "data" => "hello-buffer", "size" => 12} =
               tool(client, "buffer_get", %{"server_id" => "sample", "name" => "mcp-buf"})

      assert %{"error" => "command_error", "hint" => _} =
               tool(client, "buffer_get", %{"server_id" => "sample", "name" => "missing-buf"})

      # Observation opens, observes real topology events, and closes cleanly.
      assert %{"observation_id" => obs_id, "epoch" => 1, "cursor" => cursor} =
               tool(client, "observation_open", %{
                 "server_id" => "sample",
                 "session_ref" => session
               })

      {:ok, sref} =
        server
        |> LibTmux.Server.snapshot!()
        |> LibTmux.Snapshot.fetch_ref(:session, session["id"])

      LibTmux.Session.new_window!(server, sref, "mcp-obs-w", command: {:argv, ["/bin/cat"]})

      events =
        wait_obs_events(client, obs_id, cursor, System.monotonic_time(:millisecond) + 3_000)

      assert events != []

      assert %{"state" => "closed"} =
               tool(client, "observation_close", %{
                 "server_id" => "sample",
                 "observation_id" => obs_id
               })

      assert %{"error" => "observation_unavailable", "hint" => _} =
               tool(client, "observation_read", %{
                 "server_id" => "sample",
                 "observation_id" => obs_id,
                 "after_cursor" => 0
               })

      # Cancelled observation_open cleans up without crashing the session.
      send_call(client, "cancel-obs-1", "observation_open", %{
        "server_id" => "sample",
        "session_ref" => session
      })

      notify(client, "notifications/cancelled", %{"requestId" => "cancel-obs-1"})
      assert %{"servers" => _} = tool(client, "list_servers", %{})
    end)
  end

  defp wait_obs_events(client, obs_id, cursor, deadline) do
    case tool(client, "observation_read", %{
           "server_id" => "sample",
           "observation_id" => obs_id,
           "after_cursor" => cursor,
           "limit" => 8
         }) do
      %{"events" => [_ | _] = events} ->
        events

      %{"cursor" => next_cursor} ->
        if System.monotonic_time(:millisecond) >= deadline do
          []
        else
          receive do
          after
            25 -> wait_obs_events(client, obs_id, next_cursor, deadline)
          end
        end
    end
  end
end
