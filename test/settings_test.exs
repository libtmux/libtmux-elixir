defmodule LibTmux.SettingsTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Settings}

  doctest Settings

  test "lists the built-in options and hooks from each pinned release" do
    assert [
             %{release: "3.3", revision: "87fe00e8b44901240fc22d7120c1b31e4331f6f5"},
             %{release: "3.3a", revision: "0b355ae8114511e1ff6359272b164f1cdf718e80"},
             %{release: "3.4", revision: "9ae69c3795ab5ef6b4d760f6398cd9281151f632"},
             %{release: "3.8", revision: "7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53"},
             %{release: "3.8a", revision: "f07aba2f99e150d262f28844c2ccd6a8a34fb809"},
             %{release: "3.8b", revision: "b6643ae547bb042f925024e75b4e5d1ad7597419"}
           ] = Settings.sources()

    for {release, option_count, hook_count} <- [
          {"3.3", 116, 65},
          {"3.3a", 116, 65},
          {"3.4", 121, 65},
          {"3.8", 183, 89},
          {"3.8a", 183, 89},
          {"3.8b", 183, 89}
        ] do
      assert {:ok, options} = Settings.options(release)
      assert {:ok, hooks} = Settings.hooks(release)
      assert length(options) == option_count
      assert length(hooks) == hook_count

      for entries <- [options, hooks] do
        names = Enum.map(entries, & &1.name)
        assert names == Enum.sort(Enum.uniq(names))
      end
    end
  end

  test "finds release-specific types, scopes and exact aliases" do
    assert {:ok, %{name: "history-limit", scopes: [:session], type: :number}} =
             Settings.fetch_option("history-limit", "3.3")

    assert {:ok, %{type: :choice, choices: ["off", "on", "all"], scopes: [:window, :pane]}} =
             Settings.fetch_option("allow-passthrough", "3.8")

    assert {:ok, %{name: "display-panes-colour", type: :colour}} =
             Settings.fetch_option("display-panes-color")

    assert {:ok, %{type: :string, array?: true, scopes: [:server]}} =
             Settings.fetch_option("command-alias", "3.3a")

    assert {:error, %Error{kind: :not_found, certainty: :no_write, path: [:option, :name]}} =
             Settings.fetch_option("default-client-command", "3.4")

    assert {:ok, %{type: :command}} = Settings.fetch_option("default-client-command", "3.8")
  end

  test "finds exact hook names and distinguishes events and after-command hooks" do
    assert {:ok, %{kind: :event, scopes: [:window, :pane]}} =
             Settings.fetch_hook("pane-died", "3.3")

    assert {:ok, %{kind: :after_command, scopes: [:session]}} =
             Settings.fetch_hook("after-new-session", "3.8")

    assert {:error, %Error{kind: :not_found, certainty: :no_write, path: [:hook, :name]}} =
             Settings.fetch_hook("client-created", "3.4")

    assert {:ok, %{kind: :event, scopes: [:session]}} = Settings.fetch_hook("client-created")
  end

  test "refuses abbreviations, user names and releases without a source table" do
    assert {:error, %Error{kind: :not_found}} = Settings.fetch_option("hist")
    assert {:error, %Error{kind: :not_found}} = Settings.fetch_option("@extra")
    assert {:error, %Error{kind: :not_found}} = Settings.fetch_hook("after-new")
    assert {:error, %Error{kind: :invalid_argument}} = Settings.fetch_option(nil)

    assert {:error, %Error{kind: :unsupported_release, path: [:release]}} =
             Settings.options("3.7")
  end
end
