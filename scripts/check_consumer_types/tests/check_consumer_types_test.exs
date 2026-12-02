Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.CheckConsumerTypesTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  @fixtures Path.expand("../../../test/fixtures/compiler", __DIR__)

  test "missing expected fixture diagnostics cause the command to fail" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "check_consumer_types")
    target = Path.join(root, "test/fixtures/compiler")
    File.mkdir_p!(Path.dirname(target))
    File.cp_r!(@fixtures, target)

    File.write!(Path.join(target, "invalid_parser.ex"), "defmodule CleanFixture, do: nil\n")

    assert {message, 1} = ScriptTest.run("mix", ["run", entry])
    assert message =~ "consumer compilation did not produce the expected type diagnostics"
    assert message =~ ~s|"file":"invalid_parser.ex"|
    assert message =~ ~s|"passed":false|
  end

  test "the check refuses arguments it does not use" do
    assert {message, 1} =
             ScriptTest.run("mix", ["run", ScriptTest.script("check_consumer_types"), "--wrong"])

    assert message =~ "usage: mix run scripts/check_consumer_types.exs"
  end
end
