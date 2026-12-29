Code.require_file("mix_tasks/compile.libtmux_io.ex", __DIR__)

defmodule LibTmux.MixProject do
  use Mix.Project

  @source_url "https://github.com/libtmux/libtmux-elixir"

  def project do
    [
      app: :libtmux,
      version: "0.2.2",
      elixir: ">= 1.20.4 and < 2.0.0",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/compiler/")],
      compilers: [:libtmux_io | Mix.compilers()],
      description: "Elixir tmux client with explicit observations and operation outcomes",
      source_url: @source_url,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url},
        files: [
          "mix.exs",
          "mix_tasks",
          "c_src",
          "lib",
          "examples",
          "README.md",
          "CHANGELOG.md",
          "LICENSE",
          ".tool-versions",
          "AGENTS.md",
          ".github/CONTRIBUTING.md",
          ".github/WRITING.md",
          ".github/SCRIPTS.md",
          "assets",
          "docs",
          "priv/tmux"
        ],
        # What libtmux.org is built from; the package has no use for it.
        exclude_patterns: [~r"^docs/(pages|data|overrides)/", ~r"^docs/libtmux-docs\.toml$"]
      ],
      deps: [{:ex_doc, "~> 0.40.5", only: :dev, runtime: false}],
      docs: &docs/0
    ]
  end

  def application, do: [mod: {LibTmux.Application, []}, extra_applications: [:crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_environment), do: ["lib"]

  defp docs do
    source_ref = System.get_env("DOCS_SOURCE_REF", "main")
    blob = @source_url <> "/blob/" <> source_ref <> "/"

    # ExDoc flattens extras; keep repository-relative links in the originals.
    replacements = %{
      "README.md" => [
        {"lib", @source_url <> "/tree/" <> source_ref <> "/lib"},
        {"packages/workspace", @source_url <> "/tree/" <> source_ref <> "/packages/workspace"},
        {"packages/workspace/README.md", blob <> "packages/workspace/README.md"},
        {"packages/mcp", @source_url <> "/tree/" <> source_ref <> "/packages/mcp"},
        {"packages/mcp/README.md", blob <> "packages/mcp/README.md"},
        {"examples/readme.exs", blob <> "examples/readme.exs"},
        {"examples/interactive.exs", blob <> "examples/interactive.exs"},
        {"assets/README.md", blob <> "assets/README.md"},
        {"examples/capabilities.exs", blob <> "examples/capabilities.exs"}
      ],
      ".github/CONTRIBUTING.md" => [
        {@source_url <> "/blob/main/scripts/generate_release_map/README.md",
         blob <> "scripts/generate_release_map/README.md"},
        {"../.tool-versions", blob <> ".tool-versions"},
        {"../mix.exs", blob <> "mix.exs"},
        {"../REVIEW.md", blob <> "REVIEW.md"},
        {"../test/test_helper.exs", blob <> "test/test_helper.exs"}
      ],
      "AGENTS.md" => [
        {"mix.exs", blob <> "mix.exs"},
        {"REVIEW.md", blob <> "REVIEW.md"}
      ],
      "docs/capabilities.md" => [{"../packages/mcp/README.md", blob <> "packages/mcp/README.md"}],
      "docs/implementation.md" => [
        {"../priv/tmux/support.json", blob <> "priv/tmux/support.json"}
      ],
      "docs/advanced-execution.md" => [
        {"../examples/capture_and_read.exs", blob <> "examples/capture_and_read.exs"}
      ],
      "docs/api-examples.md" =>
        Enum.map(
          ~w(navigate watch_window send_keys rename_window create_window move_window set_layout),
          fn name ->
            {"../examples/#{name}.exs", blob <> "examples/#{name}.exs"}
          end
        ),
      "docs/ownership.md" => [{"../c_src/README.md", blob <> "c_src/README.md"}],
      "docs/owned-program-concept.md" => [
        {"../examples/compare_program_files.exs", blob <> "examples/compare_program_files.exs"},
        {"../examples/run_application.exs", blob <> "examples/run_application.exs"},
        {"../examples/interact_with_application.exs",
         blob <> "examples/interact_with_application.exs"}
      ],
      "docs/first-task.md" => [{"../README.md#installation", "readme.html#installation"}]
    }

    extras = [
      "README.md",
      "CHANGELOG.md",
      "docs/first-task.md",
      "docs/cheatsheet.md",
      "docs/standalone-demo.md",
      "docs/ship-a-cli.md",
      "docs/one-shot-actions.md",
      "docs/managed-control.md",
      "docs/supervised-control.md",
      "docs/recovery.md",
      "docs/owned-server.md",
      "docs/capabilities.md",
      "docs/owned-program-concept.md",
      "docs/advanced-execution.md",
      "docs/mental-model.md",
      "docs/observations.md",
      "docs/filtering.md",
      "docs/api-examples.md",
      "docs/schema.md",
      "docs/ownership.md",
      "docs/encoding.md",
      "docs/design.md",
      "docs/implementation.md",
      "AGENTS.md",
      ".github/CONTRIBUTING.md",
      ".github/WRITING.md",
      ".github/SCRIPTS.md",
      "LICENSE"
    ]

    extras =
      Enum.map(extras, fn source ->
        case replacements[source] do
          nil ->
            source

          links ->
            text =
              Enum.reduce(links, File.read!(source), fn {from, to}, text ->
                String.replace(text, "(" <> from <> ")", "(" <> to <> ")")
              end)

            path = Path.join([Mix.Project.build_path(), "doc_sources", source])
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, text)
            {path, source: source}
        end
      end)

    # ExDoc resolves a relative .md link by file name, and the last extra of a
    # name wins, so a link to README.md would land on a script's page. The one
    # guide that links the repository README names its page instead.
    script_links = [{"../../priv/tmux/support.json", blob <> "priv/tmux/support.json"}]

    script_extras =
      for source <- Path.wildcard("scripts/*/README.md") do
        name = source |> Path.dirname() |> Path.basename()

        text =
          Enum.reduce(script_links, File.read!(source), fn {from, to}, text ->
            String.replace(text, "(" <> from <> ")", "(" <> to <> ")")
          end)

        path = Path.join([Mix.Project.build_path(), "doc_sources", "scripts", "#{name}.md"])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, text)
        {path, source: source, filename: "script-#{name}", title: "Script: #{name}"}
      end

    extras = extras ++ script_extras

    [
      main: "readme",
      source_ref: source_ref,
      logo: "assets/logo.svg",
      assets: %{"assets" => "assets"},
      groups_for_extras: [
        Tasks:
          ~r/(first-task|cheatsheet|standalone-demo|ship-a-cli|one-shot-actions|managed-control|supervised-control|recovery|owned-server|capabilities|advanced-execution)/,
        "Concepts and reference": ~r/(mental-model|observations|filtering|schema|api-examples)/,
        "Design and internals": ~r/(ownership|encoding|design|implementation)/,
        Contributing: ~r/(AGENTS|CONTRIBUTING|WRITING|SCRIPTS|doc_sources\/scripts\/|LICENSE)/
      ],
      groups_for_modules: [
        "Observe and select": [
          LibTmux,
          LibTmux.Server,
          LibTmux.Capabilities,
          LibTmux.ReleaseMap,
          LibTmux.Capture,
          LibTmux.Snapshot,
          LibTmux.Selection,
          LibTmux.Filter,
          LibTmux.Query,
          LibTmux.Tracker,
          LibTmux.Session,
          LibTmux.Window,
          LibTmux.WindowLink,
          LibTmux.Pane,
          LibTmux.Client
        ],
        Execute: [
          LibTmux.Action,
          LibTmux.Action.CompletionError,
          LibTmux.Buffer,
          LibTmux.Program,
          LibTmux.Option,
          LibTmux.Hook,
          LibTmux.Control,
          LibTmux.Observation,
          LibTmux.Control.Request,
          LibTmux.Operation,
          LibTmux.Control.ExecutionError,
          LibTmux.Control.ScopeFailure
        ],
        "Contracts and encoding": [
          LibTmux.Ref,
          LibTmux.Error,
          LibTmux.Deadline,
          LibTmux.Command,
          LibTmux.Format,
          LibTmux.Codec,
          LibTmux.Protocol,
          LibTmux.Schema,
          LibTmux.Settings,
          LibTmux.Wire,
          LibTmux.Transport.OneShot,
          LibTmux.Transport.Native
        ]
      ],
      extras: extras
    ]
  end
end
