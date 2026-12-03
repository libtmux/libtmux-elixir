Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.CheckHexInstallTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  test "reports a missing version before it starts Hex" do
    assert {message, 1} = ScriptTest.run("elixir", [ScriptTest.script("check_hex_install")])
    assert message =~ "usage: elixir scripts/check_hex_install.exs VERSION"
    refute message =~ "Resolving Hex dependencies"
  end

  test "reports a malformed version before it starts Hex" do
    assert {message, 1} =
             ScriptTest.run("elixir", [ScriptTest.script("check_hex_install"), "latest"])

    assert message =~ "expected a Semantic Version"
    refute message =~ "Resolving Hex dependencies"
  end

  test "a compiler warning about the command itself fails at its regular entry point" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "check_hex_install")
    path = Path.join(root, "scripts/check_hex_install/check.exs")

    File.write!(
      path,
      """
      defmodule LibTmux.HexWarningFixture do
        defp unused_hex_check, do: :warning
      end
      """,
      [:append]
    )

    assert {message, 1} = ScriptTest.run("elixir", [entry, "0.1.3"])
    assert message =~ "function unused_hex_check/0 is unused"
    assert message =~ "script compilation produced warnings"
    assert message =~ "check_hex_install/check.exs"
    refute message =~ "Resolving Hex dependencies"
  end
end
