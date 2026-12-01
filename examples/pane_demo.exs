defmodule PaneDemo do
  @moduledoc "Prints the ID of the sole pane on a private tmux server."

  alias LibTmux.{Ref, Selection, Server, Snapshot}

  @doc "Runs the pane smoke test, or validates a pane reference with --pure."
  def main(["--pure"]) do
    {:ok, ref} = Ref.new(:pane, "%0", "demo")
    :ok = Ref.validate(ref, "demo")
    IO.puts("pure: ok")
  end

  def main([]) do
    {:ok, _} = Application.ensure_all_started(:libtmux)
    tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

    pane =
      Server.with_owned([executable: tmux], fn server ->
        Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
        server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      end)

    IO.puts(pane.id)
  end
end
