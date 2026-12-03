defmodule EscriptPane do
  @moduledoc "Prints the pane ID from a private tmux server."

  alias LibTmux.{Selection, Server, Snapshot}

  @doc "Runs the smoke test with the helper deployed beside the escript."
  def main([]) do
    directory = :escript.script_name() |> Path.expand() |> Path.dirname()
    tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
    helper = Path.join(directory, "libtmux_io")
    options = [executable: tmux, native_helper: helper]

    pane =
      Server.with_owned(options, fn server ->
        Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
        server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      end)

    IO.puts(pane.id)
  end
end
