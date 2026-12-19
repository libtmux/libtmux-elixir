defmodule LibTmux.QueryTest do
  use ExUnit.Case, async: true

  alias LibTmux.{
    Capture,
    Command,
    Control,
    Deadline,
    Error,
    Pane,
    Query,
    Selection,
    Server,
    Session,
    Snapshot,
    Window
  }

  test "builds immutable query plans without I/O and validates fields, criteria, and budgets" do
    query =
      Query.panes()
      |> Query.select([:active, :current_command])
      |> Query.where(active: true)
      |> Query.budget(timeout: 1000, max_commands: 10)

    assert query.entity == :pane
    assert :id in query.fields
    assert :active in query.fields
    assert :current_command in query.fields

    session_query = Query.sessions() |> Query.select([:attached])
    assert :attached_count in session_query.fields

    assert_raise ArgumentError, fn -> Query.panes() |> Query.select([:no_such_field]) end
    assert_raise Error, fn -> Query.panes() |> Query.where(no_such_field: true) end
    assert_raise ArgumentError, fn -> Query.panes() |> Query.budget(bogus: 1) end
    assert_raise ArgumentError, fn -> Query.panes() |> Query.budget(attempts: 9) end

    assert %Query{entity: :window, include: [:pane]} =
             Query.windows() |> Query.include([:pane])
  end

  @tag :integration
  test "1-pane projected query hits 1 command, handles hostile bytes, derived filters, and budgets" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      # Empty server check (0 sessions) uses <= 3 commands across all entities.
      for empty_query <- [
            Query.sessions(),
            Query.windows(),
            Query.window_links(),
            Query.panes(),
            Query.clients()
          ] do
        assert {:ok, empty_sel, empty_diag} =
                 Query.fetch_with_diagnostics(empty_query, server)

        assert empty_diag.commands <= 3
        assert Enum.to_list(empty_sel) == []
      end

      %{id: s0_id} = Server.new_session!(server, "s0", command: {:argv, ["/bin/cat"]})
      pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()

      # Derived :attached filter works with projected select (root and nested).
      attached_sessions =
        Query.sessions()
        |> Query.select([:id, :name])
        |> Query.where(attached: false)
        |> Query.fetch!(server)

      assert [%{id: ^s0_id}] = Enum.to_list(attached_sessions)

      nested_windows =
        Query.windows()
        |> Query.select([:id])
        |> Query.where(sessions: [some: [attached: false]])
        |> Query.fetch!(server)

      assert length(Enum.to_list(nested_windows)) == 1

      # include/2 on the root entity does not overwrite select/2.
      narrow_session =
        Query.sessions()
        |> Query.select([:id, :name])
        |> Query.include([:session])
        |> Query.fetch!(server)
        |> Selection.one!()

      assert narrow_session.attached_count == :unloaded
      assert narrow_session.attached == :unloaded

      # budget(timeout:) can be overridden by call-site deadline:.
      assert {:ok, _} =
               Query.panes()
               |> Query.budget(timeout: 1000)
               |> Query.fetch(server, deadline: Deadline.new(2000))

      # max_commands: 1 refuses multi-command queries cleanly.
      assert {:error, %Error{kind: :resource_limit, details: %{reason: :commands}}} =
               Query.windows()
               |> Query.include([:pane])
               |> Query.budget(max_commands: 1)
               |> Query.fetch(server)

      # Facade delegates work identically.
      assert [%Pane{}] =
               LibTmux.query(:pane)
               |> Query.select([:id])
               |> LibTmux.fetch!(server)
               |> Enum.to_list()

      # Empty title and hostile title with tab, LF, CR, backslash, dollar, and format syntax.
      assert {:ok, _} = Server.run(server, Command.new("select-pane", ["-t", pane.id, "-T", ""]))

      assert [%{title: ""}] =
               Query.panes()
               |> Query.select([:id, :title])
               |> Query.fetch!(server)
               |> Enum.to_list()

      hostile_title = "a\tb\nc\rd\\e$HOME\#{pane_id}\x01end"

      assert {:ok, _} =
               Server.run(
                 server,
                 Command.new("select-pane", ["-t", pane.id, "-T", hostile_title])
               )

      # Zero clients uses 2 commands (list + identity probe).
      assert {:ok, clients, client_diag} =
               Query.clients() |> Query.fetch_with_diagnostics(server)

      assert client_diag.commands == 2
      assert Enum.to_list(clients) == []

      # Warm up and benchmark 1-pane projected query.
      query = Query.panes() |> Query.select([:id, :active, :title, :current_command])
      {:ok, _, _} = Query.fetch_with_diagnostics(query, server)

      samples =
        for _ <- 1..15 do
          t0 = System.monotonic_time(:microsecond)
          {:ok, sel, diag} = Query.fetch_with_diagnostics(query, server)
          {(System.monotonic_time(:microsecond) - t0) / 1000.0, diag.commands, Enum.to_list(sel)}
        end

      cmds = samples |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      assert cmds == [1]

      median_ms =
        samples
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()
        |> Enum.at(div(length(samples), 2))

      {:ok, _, capture_diag} = Capture.fetch_with_diagnostics(server, [])

      capture_ms =
        for _ <- 1..5 do
          t0 = System.monotonic_time(:microsecond)
          {:ok, _, _} = Capture.fetch_with_diagnostics(server, [])
          (System.monotonic_time(:microsecond) - t0) / 1000.0
        end
        |> Enum.sort()
        |> Enum.at(2)

      IO.puts(
        "Query 1-pane benchmark: commands=#{inspect(cmds)} (vs capture #{capture_diag.commands}) median_ms=#{Float.round(median_ms, 2)} (vs capture #{Float.round(capture_ms, 2)} ms)"
      )

      assert median_ms < capture_ms / 3

      # Verify hostile title matches Capture byte-for-byte and unselected field stays :unloaded.
      captured_pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      [queried_pane] = elem(hd(samples), 2)
      assert queried_pane.title == captured_pane.title
      assert queried_pane.current_command == captured_pane.current_command
      assert queried_pane.width == :unloaded

      snap = Query.snapshot!(query, server)

      assert_raise Error, ~r/field_not_loaded/, fn ->
        snap |> Snapshot.panes() |> Selection.where(width: 80) |> Enum.to_list()
      end
    end)
  end

  @tag :integration
  test "client overflow fallback uses -c and returns every attached client" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{id: sid} = Server.new_session!(server, "cli", command: {:argv, ["/bin/cat"]})

      Control.with_connection!(
        [server: server, session: {:existing, sid}, lane: :host_qualified],
        fn _c1 ->
          Control.with_connection!(
            [server: server, session: {:existing, sid}, lane: :host_qualified],
            fn _c2 ->
              {:ok, normal, normal_diag} =
                Query.clients() |> Query.fetch_with_diagnostics(server)

              normal_ids = normal |> Enum.map(& &1.id) |> Enum.sort()
              assert length(normal_ids) == 2

              # Force bulk list-clients to overflow by 1 byte.
              {:ok, fb, fb_diag} =
                Query.clients()
                |> Query.budget(max_response_bytes: max(normal_diag.bytes - 1, 1))
                |> Query.fetch_with_diagnostics(server)

              fb_ids = fb |> Enum.map(& &1.id) |> Enum.sort()
              assert fb_ids == normal_ids
              assert [%{entity: :client, reason: :stdout_bytes}] = fb_diag.fallbacks
            end
          )
        end
      )
    end)
  end

  @tag :integration
  test "multi-session 5x20x60 relational query and overflow fallback match Capture" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      cmd = [command: {:argv, ["/bin/cat"]}]

      for s <- 1..5 do
        %{ref: sref} = Server.new_session!(server, "s#{s}", cmd)

        for w <- 2..4 do
          Session.new_window!(server, sref, "w#{s}_#{w}", cmd)
        end
      end

      base_snap = Server.snapshot!(server)
      assert length(Enum.to_list(Snapshot.sessions(base_snap))) == 5
      assert length(Enum.to_list(Snapshot.windows(base_snap))) == 20

      for window <- Snapshot.windows(base_snap) do
        pane = base_snap |> Window.panes(window) |> Selection.one!()
        Pane.split!(server, pane, Keyword.put(cmd, :axis, :vertical))
        Pane.split!(server, pane, Keyword.put(cmd, :axis, :horizontal))
      end

      # Tag exactly 1 of the 60 panes so the relational query proves strict-subset filtering.
      {:ok, full_snap, full_diag} = Capture.fetch_with_diagnostics(server, [])
      assert length(Enum.to_list(Snapshot.panes(full_snap))) == 60
      needle_pane = full_snap |> Snapshot.panes() |> Enum.at(17)

      assert {:ok, _} =
               Server.run(
                 server,
                 Command.new("select-pane", ["-t", needle_pane.id, "-T", "query-needle"])
               )

      rel_query =
        Query.windows()
        |> Query.select([:id, :name])
        |> Query.where(panes: [some: [title: "query-needle"]])

      t0 = System.monotonic_time(:microsecond)
      {:ok, rel_sel, rel_diag} = Query.fetch_with_diagnostics(rel_query, server)
      rel_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0

      assert [%{id: needle_window_id}] = Enum.to_list(rel_sel)
      assert needle_window_id == needle_pane.window_id
      assert rel_diag.commands == 2
      assert rel_diag.commands < full_diag.commands

      IO.puts(
        "Query 5x20x60 relational: commands=#{rel_diag.commands} (vs capture #{full_diag.commands}) bytes=#{rel_diag.bytes} (vs capture #{full_diag.bytes}) elapsed_ms=#{Float.round(rel_ms, 2)}"
      )

      # Trigger bounded overflow fallback and compare decoded fields against Capture.
      {:ok, ref_snap} = Capture.fetch(server, [])

      {:ok, fb_sel, fb_diag} =
        Query.panes()
        |> Query.select([:id, :title, :current_command])
        |> Query.budget(max_response_bytes: 2048)
        |> Query.fetch_with_diagnostics(server)

      fb_map = Map.new(fb_sel, &{&1.id, {&1.title, &1.current_command}})
      ref_map = Map.new(Snapshot.panes(ref_snap), &{&1.id, {&1.title, &1.current_command}})
      assert fb_map == ref_map
      assert fb_diag.fallbacks != []
    end)
  end

  test "budget/2 eagerly validates timeout and deadline types" do
    q = Query.panes()
    assert_raise ArgumentError, fn -> Query.budget(q, timeout: -1) end
    assert_raise ArgumentError, fn -> Query.budget(q, timeout: "1000") end
    assert_raise ArgumentError, fn -> Query.budget(q, deadline: 123) end

    assert_raise ArgumentError, fn ->
      Query.budget(q, timeout: 100, deadline: LibTmux.Deadline.new(100))
    end
  end
end
