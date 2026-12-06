defmodule Mix.Tasks.Libtmux.Workspace do
  use Mix.Task

  @shortdoc "Plans or applies a workspace on an explicit tmux socket"
  @moduledoc """
  Run from a Mix project that depends on libtmux_workspace.

  ```console
  $ mix libtmux.workspace plan FILE --socket PATH
  ```

  ```console
  $ mix libtmux.workspace apply FILE --socket PATH
  ```

  Use --tmux PATH to select the executable. Each run prints a JSON result.
  """
  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case LibTmuxWorkspace.CLI.run(args) do
      {:ok, data} -> Mix.shell().info(JSON.encode!(data))
      {:error, data} -> Mix.raise(JSON.encode!(data))
    end
  end
end
