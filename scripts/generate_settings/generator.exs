# Run with: elixir scripts/generate_settings.exs /path/to/local/tmux [--check]

defmodule LibTmux.Settings.Generator do
  @moduledoc false

  def main(arguments) do
    case arguments do
      [checkout] -> run(checkout, :write)
      [checkout, "--check"] -> run(checkout, :check)
      _ -> raise ArgumentError, "expected a local tmux checkout and optional --check"
    end
  end

  @revisions [
    {"3.3", "87fe00e8b44901240fc22d7120c1b31e4331f6f5"},
    {"3.3a", "0b355ae8114511e1ff6359272b164f1cdf718e80"},
    {"3.4", "9ae69c3795ab5ef6b4d760f6398cd9281151f632"},
    {"3.8", "7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53"},
    {"3.8a", "f07aba2f99e150d262f28844c2ccd6a8a34fb809"},
    {"3.8b", "b6643ae547bb042f925024e75b4e5d1ad7597419"}
  ]

  def run(checkout, mode) do
    records = Enum.map(@revisions, &release(checkout, &1))
    generated = "[\n" <> Enum.map_join(records, ",\n", &encode/1) <> "\n]\n"
    target = Path.expand("../../priv/tmux/settings.json", __DIR__)

    case mode do
      :write -> File.write!(target, generated)
      :check -> if File.read!(target) != generated, do: raise("generated settings are stale")
    end
  end

  defp release(checkout, {release, revision}) do
    {source, 0} =
      System.cmd("git", ["-C", checkout, "show", revision <> ":options-table.c"],
        env: [{"GIT_NO_LAZY_FETCH", "1"}, {"GIT_ALLOW_PROTOCOL", "file"}]
      )

    rows = table(source, "const struct options_table_entry options_table[]")
    options = options(rows, choices(source))
    hooks = hooks(rows)

    true = length(options) == length(Regex.scan(~r/^\t\{ \.name = "/m, rows))
    true = length(hooks) == length(Regex.scan(~r/^\tOPTIONS_TABLE_\w*HOOK\(/m, rows))

    %{
      source: %{release: release, revision: revision, sha256: digest(source)},
      aliases: aliases(source),
      options: ordered(options),
      hooks: ordered(hooks)
    }
  end

  defp options(rows, choices) do
    pattern = ~r/^\t\{ \.name = "([^"]+)",[^\n]*\n(.*?)^\t\},$/ms
    assignment = ~r/^\t  \.(type|scope|flags|choices) = ([\w|]+),?$/m

    for [name, body] <- Regex.scan(pattern, rows, capture: :all_but_first) do
      fields =
        Map.new(Regex.scan(assignment, body, capture: :all_but_first), fn [key, value] ->
          {key, value}
        end)

      flags = String.split(Map.get(fields, "flags", ""), "|")

      %{
        name: name,
        scopes: scopes(Map.fetch!(fields, "scope")),
        type: option_type(fields, flags),
        array: "OPTIONS_TABLE_IS_ARRAY" in flags,
        choices: if(fields["choices"], do: Map.fetch!(choices, fields["choices"]), else: [])
      }
    end
  end

  defp hooks(rows) do
    pattern = ~r/^\tOPTIONS_TABLE_(AFTER_HOOK|HOOK|WINDOW_HOOK|PANE_HOOK)\("([^"]+)"/m

    for [macro, name] <- Regex.scan(pattern, rows, capture: :all_but_first) do
      name = if macro == "AFTER_HOOK", do: "after-" <> name, else: name
      kind = if String.starts_with?(name, "after-"), do: "after_command", else: "event"
      %{name: name, kind: kind, scopes: hook_scopes(macro)}
    end
  end

  defp aliases(source) do
    table = table(source, "const struct options_name_map options_other_names[]")

    Map.new(Regex.scan(~r/^\t\{ "([^"]+)", "([^"]+)" \},$/m, table, capture: :all_but_first), fn
      [name, canonical] -> {name, canonical}
    end)
  end

  defp table(source, declaration) do
    [_, after_declaration] = String.split(source, declaration <> " = {\n", parts: 2)
    [body, _] = String.split(after_declaration, "\n};", parts: 2)
    body
  end

  defp choices(source) do
    pattern = ~r/^static const char \*(\w+)\[\] = \{\n(.*?)^\};$/ms

    Map.new(Regex.scan(pattern, source, capture: :all_but_first), fn [name, body] ->
      values = for [value] <- Regex.scan(~r/"([^"]+)"/, body, capture: :all_but_first), do: value
      {name, values}
    end)
  end

  defp option_type(fields, flags) do
    cond do
      "OPTIONS_TABLE_IS_STYLE" in flags -> "style"
      "OPTIONS_TABLE_IS_COLOUR" in flags -> "colour"
      true -> native_word(Map.fetch!(fields, "type"))
    end
  end

  defp scopes(tokens), do: tokens |> String.split("|") |> Enum.map(&native_word/1)
  defp native_word("OPTIONS_TABLE_" <> word), do: String.downcase(word)

  defp hook_scopes("WINDOW_HOOK"), do: ["window"]
  defp hook_scopes("PANE_HOOK"), do: ["window", "pane"]
  defp hook_scopes(_session_hook), do: ["session"]

  defp ordered(entries) do
    entries = Enum.sort_by(entries, & &1.name)
    true = Enum.uniq_by(entries, & &1.name) == entries
    entries
  end

  defp digest(source), do: :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower)

  defp encode(record) do
    """
      {
        "source": #{JSON.encode!(record.source)},
        "aliases": #{JSON.encode!(record.aliases)},
        "options": [
    #{encode_entries(record.options)}
        ],
        "hooks": [
    #{encode_entries(record.hooks)}
        ]
      }
    """
    |> String.trim_trailing()
  end

  defp encode_entries(entries), do: Enum.map_join(entries, ",\n", &("      " <> JSON.encode!(&1)))
end
