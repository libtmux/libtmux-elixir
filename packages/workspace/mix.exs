defmodule LibTmuxWorkspace.MixProject do
  use Mix.Project

  def project do
    [
      app: :libtmux_workspace,
      version: "0.1.0-dev",
      elixir: "~> 1.20.4",
      description: "Plan and apply named tmux sessions from versioned JSON",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/libtmux/libtmux-elixir"}
      ],
      deps: [core()]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp core do
    case System.get_env("LIBTMUX_SOURCE_DEPS") do
      "1" -> {:libtmux, path: "../.."}
      _ -> {:libtmux, "~> 0.1.4"}
    end
  end
end
