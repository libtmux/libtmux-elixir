ExUnit.start()
Code.require_file("../generator.exs", __DIR__)

defmodule LibTmux.ReleaseMap.GeneratorTest do
  use ExUnit.Case, async: true

  alias LibTmux.ReleaseMap.Generator

  @files %{
    "tmux.1" => ".It Sy \"Variable name\" Ta Sy \"Alias\"\n.It Li \"loop_name\" Ta \"\"\n.El",
    "cmd.c" => "const struct cmd_entry *cmd_table[] = { &cmd_sample_entry };",
    "cmd-sample.c" => """
    const struct cmd_entry cmd_sample_entry = {
      .name = "sample", .alias = "s", .args = { "aB::", 0, 0, NULL }
    };
    """,
    "options-table.c" => """
    const struct options_name_map options_other_names[] = {
      { "picture-size", "image-size" },
    };
    #ifdef ENABLE_IMAGES
    { .name = "image-size" }
    #endif
      OPTIONS_TABLE_AFTER_HOOK("sample"),
    """,
    "format.c" => """
    { "sample_id", FORMAT_TABLE_STRING, format_cb_sample }
    format_add(ft, "in_mode", "%s", name);
    format_add_tv(ft, "observed_at", &tv);
    """
  }

  test "registered commands, conditional settings and contextual formats retain their source" do
    rows = Generator.inventory(@files)
    assert rows[{"command", "sample"}]["flags"] == "aB::"
    assert rows[{"option", "image-size"}]["conditions"] == ["ENABLE_IMAGES"]
    assert rows[{"option", "picture-size"}]["canonical"] == "image-size"
    assert rows[{"format", "loop_name"}]["availability"] == "documented"
    assert rows[{"format", "observed_at"}]["availability"] == "contextual"
    assert rows[{"hook", "after-sample"}]["conditions"] == []
    assert rows[{"format", "in_mode"}]["availability"] == "contextual"
  end

  test "an unknown registration and missing format table stop generation" do
    assert_raise RuntimeError, "unrecognized native command entry", fn ->
      Generator.inventory(Map.delete(@files, "cmd-sample.c"))
    end

    assert_raise RuntimeError, "missing native format table", fn ->
      Generator.inventory(%{@files | "format.c" => ""})
    end
  end

  test "the entry point reports invalid arguments" do
    path = Path.expand("../generate_release_map.exs", __DIR__)
    {message, code} = System.cmd("elixir", [path], stderr_to_stdout: true)
    assert code != 0
    assert message =~ "usage: generate_release_map.exs LOCAL_TMUX_REPO [--check]"
  end
end
