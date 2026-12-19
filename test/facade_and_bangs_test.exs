defmodule LibTmux.FacadeAndBangsTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Command, Control, Error, Hook, Option, Ref, Selection, Snapshot}

  test "Selection.one and one_or_nil return error tuples for invalid criteria and unloaded fields" do
    {:ok, snapshot} =
      Snapshot.new(%{pane: [%{id: "%0"}]},
        server_instance: "inst",
        captured_from: 0,
        captured_until: 0,
        fields: %{pane: [:id]}
      )

    panes = Snapshot.panes(snapshot)

    assert {:error, %Error{kind: :invalid_filter}} = Selection.one(panes, unknown_field: 1)
    assert {:error, %Error{kind: :invalid_filter}} = Selection.one_or_nil(panes, unknown_field: 1)
    assert {:error, %Error{kind: :field_not_loaded}} = Selection.one(panes, width: 80)
    assert {:error, %Error{kind: :field_not_loaded}} = Selection.one_or_nil(panes, width: 80)

    assert_raise Error, fn -> Selection.one!(panes, unknown_field: 1) end
    assert_raise Error, fn -> Selection.one_or_nil!(panes, unknown_field: 1) end
    assert_raise Error, fn -> Selection.one!(panes, width: 80) end
    assert_raise Error, fn -> Selection.one_or_nil!(panes, width: 80) end
  end

  test "facade ref and bang helpers validate errors cleanly without I/O" do
    server = LibTmux.server(executable: "/nonexistent/tmux", socket: "/nonexistent/sock")

    assert_raise Error, fn -> LibTmux.capabilities!(server) end
    assert_raise Error, fn -> Option.set!(server, :server, "@bad name", "value") end
    assert_raise Error, fn -> Option.get!(server, :server, "@bad name") end

    cmd = Command.new("display-message", ["-p", "ok"])
    assert_raise Error, fn -> Hook.set!(server, :global_session, "not-a-hook", cmd) end
    assert_raise Error, fn -> Hook.show!(server, :global_session, "not-a-hook") end

    assert_raise Error, fn ->
      Control.with_connection!(
        [server: server, session: {:existing, "$0"}, lane: :host_qualified],
        fn _ -> :unreachable end
      )
    end

    pane = %LibTmux.Pane{id: "%1", server_instance: "inst"}
    assert {:ok, %Ref{entity: :pane, id: "%1"}} = LibTmux.ref(pane)
    assert %Ref{entity: :pane, id: "%1"} = LibTmux.ref!(pane)
  end

  @tag :integration
  test "LibTmux facade and Option/Hook bang helpers run end-to-end on an owned server" do
    tmux = LibTmux.Test.TmuxPath.executable()

    LibTmux.with_owned([executable: tmux], fn server ->
      assert %{daemon_version: _} = LibTmux.capabilities!(server)

      %{id: sid, ref: %Ref{} = session_ref} =
        LibTmux.new_session!(server, "facade", command: {:argv, ["/bin/cat"]})

      snapshot = LibTmux.snapshot!(server)
      session = snapshot |> LibTmux.sessions() |> LibTmux.one!(id: sid)
      pane = snapshot |> LibTmux.panes() |> LibTmux.one!()

      %{ref: %Ref{} = split_ref} = LibTmux.split!(server, pane, command: {:argv, ["/bin/cat"]})
      :ok = LibTmux.send_text!(server, split_ref, "hi")
      assert is_binary(LibTmux.capture!(server, split_ref))

      Option.set!(server, session, "@note", "ok")
      assert {:value, "ok"} = Option.get!(server, session, "@note")
      assert {:value, "ok"} = Option.get!(server, session_ref, "@note")

      # Inherited read with observation struct must hit :global_session, not return :unset.
      Option.set!(server, :global_session, "@global_note", "from-global")

      assert {:value, "from-global"} =
               Option.get!(server, session, "@global_note", mode: :inherited)

      # Local after-show-options hook on observation struct must be checked at session scope.
      Hook.set!(
        server,
        session,
        "after-show-options",
        Command.new("display-message", ["-p", "HOOKED"])
      )

      assert {:error, %Error{kind: :unqualified_hook}} = Option.get(server, session, "@note")
      Hook.set!(server, session, "after-show-options", Command.new("wait-for", ["-S", "noop"]))

      Hook.set!(
        server,
        session,
        "after-rename-window",
        Command.new("display-message", ["-p", "ok"])
      )

      assert %{stdout: stdout} = Hook.show!(server, session, "after-rename-window")
      assert stdout =~ "after-rename-window"

      # Dead target passed as an observation struct must still run has-session verification.
      LibTmux.Session.kill!(server, session)

      assert {:error, %Error{kind: :command_error}} = Option.set(server, session, "@note", "dead")

      assert {:error, %Error{kind: :command_error}} =
               Hook.show(server, session, "after-rename-window")
    end)
  end
end
