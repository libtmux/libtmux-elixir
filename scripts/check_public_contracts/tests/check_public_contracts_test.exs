Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.CheckPublicContractsTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  @moduletag :slow
  @moduletag reason: "Compiles isolated BEAM fixtures through the public contract command"

  setup do
    root = ScriptTest.scratch!()
    File.mkdir!(Path.join(root, "lib"))

    File.write!(Path.join(root, "mix.exs"), """
    defmodule ContractFixture.MixProject do
      use Mix.Project
      def project, do: [app: :libtmux, version: "0.1.0"]
    end
    """)

    %{root: root}
  end

  test "reports an incomplete declaration and its module, name and arity", %{root: root} do
    fixture(root, """
    @moduledoc "Fixture with a missing specification."
    @doc "Returns the value."
    def value, do: 1
    """)

    assert {message, 1} = check(root)
    assert message =~ "public contract declarations are incomplete"
    assert message =~ "ContractFixture.value/0: missing function spec"
  end

  test "an unstarted application reports the prerequisite", %{root: root} do
    assert {message, 1} =
             ScriptTest.run(
               "mix",
               ["run", "--no-start", "--no-compile", ScriptTest.script("check_public_contracts")],
               root
             )

    assert message =~ "compile the libtmux application first"
  end

  test "reports the private type named by a public declaration", %{root: root} do
    fixture(root, """
    @moduledoc "Fixture with a private type reference."
    @typep internal :: integer()
    @typedoc "Public value."
    @type public :: internal()
    """)

    assert {message, 1} = check(root)
    assert message =~ "public declarations name private types"
    assert message =~ "ContractFixture.public/0: type names private type internal/0"
  end

  test "rejects an app with no rendered public modules", %{root: root} do
    fixture(root, "@moduledoc false\n")
    assert {message, 1} = check(root)
    assert message =~ "no public documentation found in the compiled application"
  end

  test "reports a compiled module without documentation chunks", %{root: root} do
    fixture(root, "@moduledoc \"Fixture with docs disabled.\"\n", docs?: false)
    assert {message, 1} = check(root)
    assert message =~ "missing compiled documentation for ContractFixture"
  end

  test "refuses invalid arguments and keeps a previous output file", %{root: root} do
    fixture(root, "@moduledoc \"A public fixture.\"\n")
    assert {message, 1} = check(root, ["--output"])
    assert message =~ "expected no arguments or --output PATH"

    path = Path.join(root, "report.json")
    File.write!(path, "previous report")
    assert {message, 1} = check(root, ["--output", path])
    assert message =~ "file already exists"
    assert File.read!(path) == "previous report"
  end

  test "a complete app preserves the JSON output contract", %{root: root} do
    fixture(root, """
    @moduledoc "A public fixture."
    @doc "Returns the value."
    @spec value() :: integer()
    def value, do: 1
    """)

    path = Path.join(root, "report.json")
    assert {_message, 0} = check(root, ["--output", path])

    assert %{"missing" => [], "private_types" => [], "public_functions" => 1} =
             path |> File.read!() |> JSON.decode!()
  end

  test "detects transport @spec disagreement with Action dispatch lists", %{root: root} do
    File.write!(Path.join(root, "lib/fixture.ex"), """
    defmodule LibTmux.Action do
      @moduledoc false
      @type connection :: LibTmux.Server.t() | LibTmux.Control.t()
      def control_admitted_actions, do: []
      def one_shot_only_actions, do: [:capture]
    end

    defmodule LibTmux.Server do
      @moduledoc "Server."
      @typedoc "Server."
      @type t :: map()
    end

    defmodule LibTmux.Control do
      @moduledoc "Control."
      @typedoc "Control."
      @type t :: map()
    end

    defmodule LibTmux.Pane do
      @moduledoc "Pane."
      @doc "Captures."
      @spec capture(LibTmux.Action.connection(), term(), term()) :: :ok
      def capture(_conn, _ref, _opts), do: :ok
    end
    """)

    assert {message, 1} = check(root)
    assert message =~ "public transport specs disagree with Action dispatch"

    assert message =~
             "LibTmux.Pane.capture/3: @spec arg1 is connection, but Action :capture requires server_only"
  end

  test "detects dispatch overlap and local t() misclassification", %{root: root} do
    File.write!(Path.join(root, "lib/fixture.ex"), """
    defmodule LibTmux.Action do
      @moduledoc false
      @type connection :: LibTmux.Server.t() | LibTmux.Control.t()
      def control_admitted_actions, do: [:capture, :mystery]
      def one_shot_only_actions, do: [:capture]
    end

    defmodule LibTmux.Server do
      @moduledoc "Server."
      @typedoc "Server."
      @type t :: map()
    end

    defmodule LibTmux.Control do
      @moduledoc "Control."
      @typedoc "Control."
      @type t :: map()
    end

    defmodule LibTmux.Pane do
      @moduledoc "Pane."
      @typedoc "Pane."
      @type t :: map()
      @doc "Captures."
      @spec capture(t(), term(), term()) :: :ok
      def capture(_pane, _ref, _opts), do: :ok
    end
    """)

    assert {message, 1} = check(root)
    assert message =~ "Action :capture appears in both control_admitted and one_shot_only"
    assert message =~ "Action :mystery missing from TransportSpecCheck @dispatch"
    assert message =~ "LibTmux.Pane.capture/3: @spec arg1 is other"
  end

  defp check(root, arguments \\ []),
    do:
      ScriptTest.run(
        "mix",
        ["run", ScriptTest.script("check_public_contracts") | arguments],
        root
      )

  defp fixture(root, declarations, options \\ []) do
    prefix =
      if Keyword.get(options, :docs?, true), do: "", else: "Code.compiler_options(docs: false)\n"

    File.write!(
      Path.join(root, "lib/fixture.ex"),
      prefix <> "defmodule ContractFixture do\n#{declarations}end\n"
    )
  end
end
