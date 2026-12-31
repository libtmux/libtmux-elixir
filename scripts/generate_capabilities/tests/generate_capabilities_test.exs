Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.GenerateCapabilitiesTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  test "check mode refuses a changed manifest and regeneration repairs it" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "generate_capabilities")
    manifest = Path.join(root, "capabilities.json")
    published = File.read!(Path.expand("../../../capabilities.json", __DIR__))
    changed = String.replace(published, ~S("since": "3.8"), ~S("since": "3.7"))
    refute changed == published
    File.write!(manifest, changed)

    assert {message, 1} = ScriptTest.run("mix", ["run", entry, "--check"])
    assert message =~ "capability manifest is stale"
    assert message =~ "Run `mix run scripts/generate_capabilities.exs`"
    assert {_, 0} = ScriptTest.run("mix", ["run", entry])
    assert File.read!(manifest) == published
    assert {_, 0} = ScriptTest.run("mix", ["run", entry, "--check"])
  end

  test "the generator rejects unknown arguments" do
    assert {message, 1} =
             ScriptTest.run("mix", ["run", ScriptTest.script("generate_capabilities"), "--wrong"])

    assert message =~ "expected no arguments or --check"
  end
end
