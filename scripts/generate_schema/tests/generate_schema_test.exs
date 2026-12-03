Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.GenerateSchemaTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  test "check mode refuses a stale document and regeneration repairs it" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "generate_schema")
    File.mkdir!(Path.join(root, "docs"))
    File.write!(Path.join(root, "docs/schema.md"), "Stale schema\n")

    assert {message, 1} = ScriptTest.run("mix", ["run", entry, "--check"])
    assert message =~ "generated schema is stale"
    assert {_, 0} = ScriptTest.run("mix", ["run", entry])
    assert {_, 0} = ScriptTest.run("mix", ["run", entry, "--check"])
  end

  test "the generator rejects unknown arguments" do
    assert {message, 1} =
             ScriptTest.run("mix", ["run", ScriptTest.script("generate_schema"), "--wrong"])

    assert message =~ "expected no arguments or --check"
  end
end
