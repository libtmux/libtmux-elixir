Code.require_file("mix_tasks/compile.libtmux_mcp_stdio.ex", __DIR__)

defmodule LibTmuxMcp.MixProject do
  use Mix.Project

  def project do
    [
      app: :libtmux_mcp,
      version: "0.1.0-dev",
      elixir: "~> 1.20.4",
      compilers: [:libtmux_mcp_stdio | Mix.compilers()],
      description: "A host-authorized Model Context Protocol server for tmux",
      package: [
        licenses: ["MIT"],
        files: ~w(mix.exs mix_tasks c_src lib README.md client.md examples/read_pane.go LICENSE),
        links: %{"Source" => "https://github.com/libtmux/libtmux-elixir"}
      ],
      deps: [
        dependency(:libtmux, "~> 0.1.4", "LIBTMUX_MCP_CORE_PATH", override: true),
        dependency(:libtmux_workspace, "~> 0.1.0-dev", "LIBTMUX_MCP_WORKSPACE_PATH", [])
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto, :logger]]

  defp dependency(app, requirement, variable, options) do
    case System.get_env(variable) do
      nil -> {app, requirement}
      path -> {app, Keyword.put(options, :path, Path.expand(path))}
    end
  end
end
