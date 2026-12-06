Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.CheckExamplesHelper do
  @moduledoc false

  alias LibTmux.ScriptTest

  @root Path.expand("../../..", __DIR__)

  def root, do: @root

  def project! do
    root = ScriptTest.scratch!()

    for item <-
          ~w(mix.exs mix_tasks c_src lib examples docs priv assets CHANGELOG.md README.md LICENSE AGENTS.md .tool-versions .github) do
      File.cp_r!(Path.join(@root, item), Path.join(root, item))
    end

    File.mkdir!(Path.join(root, "test"))
    File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")
    write_quickstart(root, "assert(true)")
    root
  end

  def write_quickstart(root, assertion) do
    File.write!(Path.join(root, "test/quickstart_example_integration_test.exs"), """
    defmodule QuickstartFixture do
      use ExUnit.Case
      test "checks the command verdict", do: #{assertion}
    end
    """)
  end

  def check(root, env \\ [{"LIBTMUX_TEST_TMUX", "/bin/false"}]) do
    ScriptTest.run("mix", ["run", ScriptTest.script("check_package"), "--examples"], root, env)
  end
end

defmodule LibTmux.CheckExamplesWarningsTest do
  use ExUnit.Case, async: true

  alias LibTmux.CheckExamplesHelper, as: Helper
  alias LibTmux.ScriptTest

  @moduletag :slow
  @moduletag reason: "Exercises the packed example entry point in fresh local projects"

  test "the optional example checker fails on warnings before it packs" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "check_package")
    scripts = Path.join(root, "scripts")

    File.cp_r!(
      Path.join(Helper.root(), "scripts/check_examples"),
      Path.join(scripts, "check_examples")
    )

    path = Path.join(scripts, "check_examples/check.exs")

    File.write!(
      path,
      """
      defmodule LibTmux.WarningFixture do
        defp unused_example_check, do: :warning
      end
      """,
      [:append]
    )

    assert {message, 1} = ScriptTest.run("mix", ["run", entry, "--examples"])
    assert message =~ "function unused_example_check/0 is unused"
    assert message =~ "script compilation produced warnings"
    assert message =~ "check_examples/check.exs"
    refute message =~ "Building libtmux"
  end

  test "a missing tmux executable reports the example prerequisite" do
    root = Helper.project!()
    path = ScriptTest.path_without!(root, "tmux")

    assert {message, 1} =
             Helper.check(root, [
               {"PATH", path},
               {"LIBTMUX_TEST_TMUX", nil},
               {"LIBTMUX_TMUX", nil}
             ])

    assert message =~ "packed examples require tmux"
  end
end

defmodule LibTmux.CheckExamplesResultTest do
  use ExUnit.Case, async: true

  alias LibTmux.CheckExamplesHelper, as: Helper

  @moduletag :slow
  @moduletag reason: "Exercises the packed example entry point in fresh local projects"

  test "an unexpected packed example result names the program and preserves its output" do
    root = Helper.project!()

    File.write!(
      Path.join(root, "examples/readme.exs"),
      "IO.puts(~s|{\"active_panes\":[\"wrong\"]}|)\n"
    )

    assert {message, 1} = Helper.check(root)
    assert message =~ "packed readme returned an unexpected result"
    assert message =~ "wrong"
  end
end

defmodule LibTmux.CheckExamplesFailureTest do
  use ExUnit.Case, async: true

  alias LibTmux.CheckExamplesHelper, as: Helper

  @moduletag :slow
  @moduletag reason: "Exercises the packed example entry point in fresh local projects"

  test "a packed child failure reports the exit status and original diagnostic" do
    root = Helper.project!()

    File.write!(
      Path.join(root, "examples/readme.exs"),
      "raise \"fixture failed inside the example\"\n"
    )

    assert {message, 1} = Helper.check(root)
    assert message =~ "exit 1, expected 0"
    assert message =~ "fixture failed inside the example"
  end
end

defmodule LibTmux.CheckExamplesQuickstartTest do
  use ExUnit.Case, async: true

  alias LibTmux.CheckExamplesHelper, as: Helper

  @moduletag :slow
  @moduletag reason: "Exercises the packed example entry point in fresh local projects"

  test "a quickstart failure reports the child failure before running the examples" do
    root = Helper.project!()
    Helper.write_quickstart(root, ~s|flunk("quickstart fixture chose failure")|)

    assert {message, 1} = Helper.check(root)
    assert message =~ "packed quickstart failed with exit"
    assert message =~ "quickstart fixture chose failure"
    refute message =~ "PASS: packed query_values"
  end
end
