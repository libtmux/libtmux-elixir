defmodule EmbeddedEscriptPane do
  @moduledoc "Prints a private pane ID using the helper built into the escript."

  alias LibTmux.{Selection, Server, Snapshot}
  alias LibTmux.Transport.Native

  @helper_path Native.executable()
  @external_resource @helper_path
  @helper File.read!(@helper_path)

  @doc "Runs the server with an embedded helper in its private directory."
  def main([]) do
    tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
    options = [executable: tmux, native_helper: {:embedded, @helper}]

    pane =
      Server.with_owned(options, fn server ->
        Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
        server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      end)

    IO.puts(pane.id)
  end
end
