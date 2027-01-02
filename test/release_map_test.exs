defmodule LibTmux.ReleaseMapTest do
  use ExUnit.Case, async: true

  alias LibTmux.{ReleaseMap, Schema}

  doctest LibTmux.ReleaseMap

  test "a release query distinguishes additions from primitives already present at the floor" do
    assert {:ok, ~w(3.7 3.7a 3.7b 3.7c 3.8 3.8a 3.8b)} =
             ReleaseMap.releases({:command, "new-pane"})

    assert {:ok, ~w(3.7 3.7a 3.7b 3.7c 3.8 3.8a 3.8b)} = ReleaseMap.releases({:command, "newp"})
    assert {:ok, releases} = ReleaseMap.releases({:command, "split-window"})
    assert hd(releases) == "3.3"
    assert {:error, :unlisted} = ReleaseMap.lookup("3.6b", {:command, "newp"})

    assert {:ok, %{source: "cmd-split-window.c", name: "new-pane", alias: "newp", commit: commit}} =
             ReleaseMap.lookup("3.8", {:command, "newp"})

    assert commit == "7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53"
    assert {:error, :unknown_release} = ReleaseMap.lookup("next", {:command, "new-pane"})
  end

  test "native flag definitions preserve required, optional and bare arguments" do
    assert {:ok, %{argument: :required}} = ReleaseMap.lookup("3.8", {:flag, "splitw", "-l"})
    assert {:ok, %{argument: :none}} = ReleaseMap.lookup("3.3", {:flag, "splitw", "-h"})
    assert {:ok, %{argument: :optional}} = ReleaseMap.lookup("3.8", {:flag, "resize-pane", "-D"})
    assert {:error, :unlisted} = ReleaseMap.lookup("3.3", {:flag, "new-pane", "-L"})
    assert {:error, :invalid_subject} = ReleaseMap.releases({:flag, "split-window", "-xyz"})
  end

  test "settings, hooks, static and context-specific formats carry their pinned source" do
    assert {:ok, %{source: "options-table.c"}} = ReleaseMap.lookup("3.3", {:option, "base-index"})

    assert {:ok, %{source: "options-table.c"}} =
             ReleaseMap.lookup("3.3", {:hook, "after-split-window"})

    assert {:ok, %{availability: :table}} = ReleaseMap.lookup("3.3a", {:format, "session_id"})

    assert {:ok, %{availability: :contextual}} =
             ReleaseMap.lookup("3.8", {:format, "popup_mouse_x"})

    assert {:ok, %{build_conditions: ["ENABLE_SIXEL"]}} =
             ReleaseMap.lookup("3.8", {:format, "sixel_support"})

    assert {:error, :unlisted} = ReleaseMap.lookup("3.8", {:option, "@my-option"})
  end

  test "native setting aliases and format timestamps resolve to their literal release sources" do
    assert {:ok, %{name: "clock-mode-colour"}} =
             ReleaseMap.lookup("3.3", {:option, "clock-mode-color"})

    assert {:ok, %{name: "prompt-cursor-colour"}} =
             ReleaseMap.lookup("3.8", {:option, "prompt-cursor-color"})

    assert {:ok, %{source: "cmd-show-messages.c"}} =
             ReleaseMap.lookup("3.3", {:format, "message_time"})

    assert {:ok, %{source: "cmd-show-options.c"}} =
             ReleaseMap.lookup("3.8", {:format, "hook_fire_time"})

    assert {:ok, %{source: "tmux.1", availability: :documented}} =
             ReleaseMap.lookup("3.8", {:format, "next_window_index"})
  end

  test "lookup retains a removed hook and an optional flag argument change" do
    assert {:ok, _} = ReleaseMap.lookup("3.7c", {:hook, "after-queue"})
    assert {:error, :unlisted} = ReleaseMap.lookup("3.8", {:hook, "after-queue"})
    assert {:ok, %{argument: :none}} = ReleaseMap.lookup("3.3", {:flag, "resize-pane", "-D"})
    assert {:ok, ["3.8", "3.8a", "3.8b"]} = ReleaseMap.releases({:command, "switch-mode"})
  end

  test "schema metadata has source coverage for native fields and leaves derived fields explicit" do
    for entity <- Schema.entities(), {_name, field} <- Schema.fields(entity) do
      if field.format do
        assert {:ok, [first | _]} = ReleaseMap.releases({:format, field.format})
        assert field.first_listed_release == first
      else
        assert is_nil(field.first_listed_release)
      end
    end
  end
end
