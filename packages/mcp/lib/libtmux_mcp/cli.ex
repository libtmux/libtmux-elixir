defmodule LibTmuxMcp.CLI do
  @moduledoc "STDIO entry point for the host-authorized libtmux MCP server."

  alias LibTmuxMcp.{Config, Session}

  @doc "Runs the STDIO server with the host configuration selected by LIBTMUX_MCP_CONFIG."
  def main do
    :ok = :logger.set_primary_config(:level, :none)
    path = System.get_env("LIBTMUX_MCP_CONFIG")

    with {:ok, _} <- Application.ensure_all_started(:libtmux_mcp),
         {:ok, _} <- Config.startup(path),
         :ok <- Session.run(path) do
      :ok
    else
      {:error, reason} ->
        IO.puts(:stderr, "libtmux_mcp stopped: #{inspect(reason, limit: 4)}")
        System.halt(1)
    end
  end
end
