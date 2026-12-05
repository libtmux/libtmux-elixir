# Run with: elixir scripts/check_runtime/tests/check_runtime_test.exs
#
# The runtime check names the profiles it accepts, and the custom one asserts
# nothing.

Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule CheckRuntimeTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  @root Path.expand("../../..", __DIR__)
  @script Path.expand("../check_runtime.exs", __DIR__)

  defp check(arguments),
    do: System.cmd("elixir", [@script | arguments], cd: @root, stderr_to_stdout: true)

  test "the custom profile prints the runtime identity and asserts nothing" do
    {output, 0} = check(["custom"])
    identity = JSON.decode!(String.trim(output))

    assert identity["profile"] == "custom"
    assert identity |> Map.keys() |> Enum.sort() == ["compiled_otp", "elixir", "otp", "profile"]
    assert identity["elixir"] == System.version()
  end

  test "installation guides pair each supported runtime series with its minimum" do
    support = @root |> Path.join("priv/tmux/support.json") |> File.read!() |> JSON.decode!()

    for path <- ["README.md", ".github/CONTRIBUTING.md", "docs/implementation.md"] do
      guide =
        @root
        |> Path.join(path)
        |> File.read!()
        |> String.replace("`", "")
        |> String.split()
        |> Enum.join(" ")

      for {runtime, key} <- [{"Elixir", "elixir"}, {"Erlang/OTP", "otp"}] do
        %{"line" => series, "minimum" => minimum} = Map.fetch!(support, key)
        requirement = "#{runtime} #{series}.x (minimum #{minimum})"
        assert guide =~ requirement, "#{path} must list #{requirement}"
      end
    end
  end

  test "an unknown profile is refused" do
    {output, status} = check(["everything"])
    assert status != 0
    assert output =~ "expected reference, tracking or custom"
  end

  test "a missing profile is refused" do
    assert {output, status} = check([])
    assert status != 0
    assert output =~ "expected reference, tracking or custom"
  end

  test "the shared loader and launcher refuse warnings before dispatch" do
    root = ScriptTest.scratch!()
    entry = ScriptTest.copy_script!(root, "check_runtime")
    scripts = Path.join(root, "scripts")
    runner = Path.join(scripts, "test.exs")
    File.cp!(ScriptTest.script("test"), runner)
    suite = Path.join(scripts, "probe/tests/probe_test.exs")
    File.mkdir_p!(Path.dirname(suite))

    File.write!(suite, """
    defmodule ScriptRegistrationFixture do
      use ExUnit.Case
      test "registers a case", do: assert(true)
    end
    """)

    for source <- [Path.join(scripts, "support/script.exs"), entry] do
      original = File.read!(source)

      File.write!(
        source,
        """
        defmodule RuntimeEntryWarningFixture do
          defp unused_entry, do: :warning
        end
        """,
        [:append]
      )

      assert {message, 1} = ScriptTest.run("elixir", [entry, "custom"])
      assert message =~ "function unused_entry/0 is unused"
      assert message =~ "script compilation produced warnings"
      refute message =~ ~s|"profile":"custom"|

      assert {message, 1} = ScriptTest.run("elixir", [runner])
      assert message =~ "function unused_entry/0 is unused"
      assert message =~ "script compilation produced warnings"
      refute message =~ "Result: 1 passed"

      File.write!(source, original)
    end
  end
end
