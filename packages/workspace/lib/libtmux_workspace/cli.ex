defmodule LibTmuxWorkspace.CLI do
  @moduledoc "Entry point for the workspace Mix task and release applications."
  alias LibTmux.{Error, Server}
  alias LibTmuxWorkspace, as: Workspace
  alias LibTmuxWorkspace.Plan

  @spec run([String.t()]) :: {:ok, map()} | {:error, map()}
  def run(args) do
    with {opts, [mode, file], []} when mode in ["plan", "apply"] <-
           OptionParser.parse(args, strict: [socket: :string, tmux: :string]),
         "/" <> _ = socket <- opts[:socket],
         "/" <> _ = tmux <-
           Keyword.get_lazy(opts, :tmux, fn -> System.find_executable("tmux") end),
         {:ok, manifest, _digest} <- Workspace.load_file(file),
         server = Server.new(executable: tmux, socket: socket),
         {:ok, plan} <- Workspace.plan(server, manifest) do
      result(mode, server, plan)
    else
      {:error, %Error{} = error} -> {:error, describe(error)}
      _ -> {:error, %{error: "expected plan|apply FILE --socket /path [--tmux /path]"}}
    end
  end

  defp result("plan", _, plan), do: {:ok, %{plan: Plan.describe(plan)}}

  defp result("apply", server, plan) do
    case Workspace.apply(server, plan) do
      {:ok, journal} ->
        {:ok, %{journal: Workspace.public_journal(journal)}}

      {:error, error, journal} ->
        {:error, Map.put(describe(error), :journal, Workspace.public_journal(journal))}
    end
  end

  defp describe(%Error{} = error),
    do: %{error: error.kind, phase: error.phase, certainty: error.certainty, path: error.path}
end
