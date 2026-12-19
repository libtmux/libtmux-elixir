defmodule LibTmux.BufferTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Buffer, Error, Pane, Ref, Selection, Server, Snapshot}

  test "validates buffer names, bounds, and flags before I/O" do
    server = Server.new(executable: "/nonexistent/tmux", socket: "/nonexistent/sock")
    pane = %Ref{entity: :pane, id: "%0", server_instance: "inst"}

    assert {:error, %Error{kind: :invalid_command, path: [:options, :name]}} =
             Buffer.set(server, "hi", name: "-bad")

    assert {:error, %Error{kind: :invalid_command, path: [:options, :name]}} =
             Buffer.get(server, name: "bad name")

    assert {:error, %Error{kind: :invalid_command, path: [:data]}} =
             Buffer.set(server, "")

    assert {:error, %Error{kind: :resource_limit}} =
             Buffer.set(server, "12345", max_bytes: 4)

    assert {:error, %Error{kind: :invalid_command, path: [:options, :delete]}} =
             Buffer.paste(server, pane, delete: :yes)

    assert {:error, %Error{kind: :invalid_target}} =
             Buffer.paste(server, %Ref{entity: :window, id: "@0", server_instance: "inst"})

    assert_raise Error, fn -> Buffer.set!(server, "12345", max_bytes: 4) end
  end

  @tag :integration
  test "round-trips 8 KiB hostile binary payload, lists, pastes, and deletes" do
    tmux = LibTmux.Test.TmuxPath.executable()

    Server.with_owned([executable: tmux], fn server ->
      %{ref: session} = Server.new_session!(server, "buf", command: {:argv, ["/bin/cat"]})
      pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()

      hostile = :binary.copy(<<0, 1, 2, 10, 13, 0xFF, 0xFE, "payload!">>, 512)
      assert byte_size(hostile) == 7680

      before_dirs = Path.wildcard(Path.join(System.tmp_dir!(), "ltx-buf-*"))
      :ok = Buffer.set!(server, hostile, name: "bin")
      assert Buffer.get!(server, name: "bin") == hostile
      assert Path.wildcard(Path.join(System.tmp_dir!(), "ltx-buf-*")) == before_dirs

      assert {:error, %Error{kind: :resource_limit}} =
               Buffer.get(server, name: "bin", max_bytes: 16)

      # Externally created buffer with a tab in its name decodes cleanly via escaped-v1
      # on tmux releases that permit control bytes in buffer names (tmux 3.8 rejects them).
      case Server.run(server, LibTmux.Command.new("set-buffer", ["-b", "a\tb", "tabbed"])) do
        {:ok, _} ->
          listed = Buffer.list!(server)
          assert %Buffer{name: "bin", size: 7680} in listed
          assert %Buffer{name: "a\tb", size: 6} in listed

          assert {:ok, _} =
                   Server.run(server, LibTmux.Command.new("delete-buffer", ["-b", "a\tb"]))

        {:error, %Error{kind: :command_error, details: %{stderr: stderr}}} ->
          assert stderr =~ "invalid buffer name"
      end

      assert [%Buffer{name: "bin", size: 7680}] = Buffer.list!(server)

      # Verify replace_lf: false preserves LF (0a) while replace_lf: true converts LF to CR (0d).
      %{ref: od_pane} =
        Pane.split!(server, pane,
          axis: :vertical,
          command:
            {:shell,
             "stty raw -echo; #{tmux} wait-for -S buf-lf-ready; od -An -tx1 -N3 | tr -d ' '; sleep 5"}
        )

      :ok = Server.wait_for!(server, "buf-lf-ready", timeout: 2000)
      :ok = Buffer.set!(server, "A\nB", name: "lf")
      :ok = Buffer.paste!(server, od_pane, name: "lf", session: session, replace_lf: false)
      Pane.wait_for_text!(server, od_pane, "410a42", timeout: 2000)

      %{ref: cr_pane} =
        Pane.split!(server, pane,
          axis: :vertical,
          command:
            {:shell,
             "stty raw -echo; #{tmux} wait-for -S buf-cr-ready; od -An -tx1 -N3 | tr -d ' '; sleep 5"}
        )

      :ok = Server.wait_for!(server, "buf-cr-ready", timeout: 2000)
      :ok = Buffer.set!(server, "A\nB", name: "cr")
      :ok = Buffer.paste!(server, cr_pane, name: "cr", bracketed: true, replace_lf: true)
      Pane.wait_for_text!(server, cr_pane, "410d42", timeout: 2000)

      :ok = Pane.kill!(server, od_pane)
      :ok = Pane.kill!(server, cr_pane)
      :ok = Buffer.delete!(server, name: "lf")
      :ok = Buffer.delete!(server, name: "cr")

      text = String.duplicate("BUF_OK_", 200)
      :ok = Buffer.set!(server, text, name: "paste")
      :ok = Buffer.paste!(server, pane, name: "paste", delete: true)

      assert [%Buffer{name: "bin", size: 7680}] = Buffer.list!(server)
      :ok = Buffer.delete!(server, name: "bin")
      assert [] = Buffer.list!(server)

      # Verify pasted text reached the pane.
      screen = Pane.wait_for_text!(server, pane, "BUF_OK_BUF_OK_", timeout: 2000)
      assert is_binary(screen)
    end)
  end
end
