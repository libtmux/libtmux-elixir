defmodule LibTmux.ReleaseMap.Generator do
  @moduledoc false

  @versions ~w(3.3 3.3a 3.4 3.5 3.5a 3.6 3.6a 3.6b 3.7 3.7a 3.7b 3.7c 3.8 3.8a 3.8b)
  @commands ~r/const struct cmd_entry (\w+)\s*=\s*\{(.*?)\n\};/s
  @static_formats ~r/\{\s*"([\w]+)"\s*,\s*FORMAT_TABLE_\w+,\s*(\w+)/
  @format_calls ~r/\bformat_add(?:_tv|_cb)?\s*\(\s*[^,]+,\s*"([\w]+)"/
  @options ~r/\{\s*\.name\s*=\s*"([\w-]+)"/
  @hooks ~r/^\s*OPTIONS_TABLE_(AFTER_HOOK|HOOK|PANE_HOOK|WINDOW_HOOK)\("([\w-]+)"\s*[,)]/m

  def render(repo) do
    {lines, _} =
      Enum.map_reduce(@versions, %{}, fn release, previous ->
        commit = git!(repo, ["rev-parse", "--verify", release <> "^{commit}"]) |> String.trim()
        archive = git!(repo, ["archive", "--format=tar", commit])
        {:ok, members} = :erl_tar.extract({:binary, archive}, [:memory])

        files =
          for {name, contents} <- members,
              name = List.to_string(name),
              Path.dirname(name) == "." and (Path.extname(name) == ".c" or name == "tmux.1"),
              into: %{},
              do: {name, contents}

        features = inventory(files)

        changes =
          for {kind, name} = key <- Enum.sort(Enum.uniq(Map.keys(previous) ++ Map.keys(features))),
              previous[key] != features[key],
              do: [release, kind, name, features[key]]

        {[[release, commit] | changes], features}
      end)

    for page <- lines, row <- page, into: "", do: JSON.encode!(row) <> "\n"
  end

  defp git!(repo, args) do
    options = [cd: repo, env: [{"GIT_NO_LAZY_FETCH", "1"}, {"GIT_ALLOW_PROTOCOL", "file"}]]

    case System.cmd("git", ["-c", "core.hooksPath=/dev/null" | args], options) do
      {output, 0} -> output
      {_, code} -> raise "local git #{hd(args)} exited with #{code} in #{repo}"
    end
  end

  def inventory(files) do
    cmd_table = Map.fetch!(files, "cmd.c")
    [_, registered] = Regex.run(~r/cmd_table\[\]\s*=\s*\{(.*?)\};/s, cmd_table)

    registered =
      Regex.scan(~r/&(cmd_\w+_entry)/, registered, capture: :all_but_first) |> List.flatten()

    commands =
      for {path, body} <- files,
          [_, id, entry] <- Regex.scan(@commands, body),
          id in registered,
          into: %{} do
        [_, name] = Regex.run(~r/\.name\s*=\s*"([^"]+)"/, entry)
        [_, flags] = Regex.run(~r/\.args\s*=\s*\{\s*"([^"]*)"/, entry)
        alias_name = Regex.run(~r/\.alias\s*=\s*"([^"]+)"/, entry, capture: :all_but_first)

        {{"command", name},
         %{"source" => path, "alias" => List.first(alias_name || []), "flags" => flags}}
      end

    if map_size(commands) != length(registered), do: raise("unrecognized native command entry")

    options_table = Map.fetch!(files, "options-table.c")
    option_rows = declarations(options_table, @options, fn [name] -> {"option", name} end)

    [_, mappings] = Regex.run(~r/options_other_names\[\]\s*=\s*\{(.*?)\};/s, options_table)

    aliases =
      for [other, canonical] <-
            Regex.scan(~r/\{\s*"([\w-]+)"\s*,\s*"([\w-]+)"/, mappings, capture: :all_but_first),
          into: %{} do
        info = Map.fetch!(option_rows, {"option", canonical})
        {{"option", other}, Map.put(info, "canonical", canonical)}
      end

    hook_rows =
      declarations(options_table, @hooks, fn
        ["AFTER_HOOK", command] -> {"hook", "after-" <> command}
        [_, hook] -> {"hook", hook}
      end)

    formats = Map.fetch!(files, "format.c")
    callbacks = callback_conditions(formats)

    static =
      for [_, name, callback] <- Regex.scan(@static_formats, formats), into: %{} do
        {{"format", name},
         %{
           "source" => "format.c",
           "availability" => "table",
           "conditions" => Map.get(callbacks, callback, [])
         }}
      end

    if map_size(static) == 0, do: raise("missing native format table")

    manual = Map.fetch!(files, "tmux.1")
    [_, variables] = Regex.run(~r/\.It Sy "Variable name"[^\n]*\n(.*?)\n\.El/s, manual)

    documented =
      for [name] <- Regex.scan(~r/^\.It Li "([\w]+)" Ta/m, variables, capture: :all_but_first),
          into: %{} do
        {{"format", name}, %{"source" => "tmux.1", "availability" => "documented"}}
      end

    contextual =
      for {path, source} <- files,
          Path.extname(path) == ".c",
          [name] <- Regex.scan(@format_calls, source, capture: :all_but_first),
          do: {{"format", name}, path}

    contextual =
      Map.new(Enum.group_by(contextual, &elem(&1, 0), &elem(&1, 1)), fn {key, paths} ->
        sources = paths |> Enum.uniq() |> Enum.sort()
        {key, %{"source" => hd(sources), "availability" => "contextual", "contexts" => sources}}
      end)

    commands
    |> Map.merge(option_rows)
    |> Map.merge(aliases)
    |> Map.merge(documented)
    |> Map.merge(hook_rows)
    |> Map.merge(contextual)
    |> Map.merge(static)
  end

  defp declarations(source, regex, key) do
    for [match | captures] <- Regex.scan(regex, source, return: :index), into: %{} do
      {offset, _} = match
      names = Enum.map(captures, fn {start, length} -> binary_part(source, start, length) end)

      conditions =
        source |> binary_part(0, offset) |> String.split("\n") |> Enum.reduce([], &guard/2)

      {key.(names), %{"source" => "options-table.c", "conditions" => Enum.reverse(conditions)}}
    end
  end

  defp callback_conditions(source) do
    for [_, callback, body] <- Regex.scan(~r/\n(format_cb_\w+)\([^\n]*\)\n\{(.*?)\n\}/s, source),
        into: %{} do
      conditions = Regex.scan(~r/^#(?:ifdef|ifndef|if)\s+(.+)$/m, body, capture: :all_but_first)
      {callback, conditions |> List.flatten() |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp guard("#ifdef " <> name, stack), do: [String.trim(name) | stack]
  defp guard("#ifndef " <> name, stack), do: ["!(" <> String.trim(name) <> ")" | stack]
  defp guard("#if " <> expr, stack), do: [String.trim(expr) | stack]
  defp guard("#endif" <> _, [_ | rest]), do: rest
  defp guard("#else" <> _, [expr | rest]), do: ["!(" <> expr <> ")" | rest]
  defp guard("#elif " <> expr, [_ | rest]), do: [String.trim(expr) | rest]
  defp guard(_line, stack), do: stack

  def main(args) do
    {repo, mode} =
      case args do
        [repo] -> {repo, :write}
        [repo, "--check"] -> {repo, :check}
        _ -> raise ArgumentError, "usage: generate_release_map.exs LOCAL_TMUX_REPO [--check]"
      end

    path = Path.expand("../../priv/tmux/release-map.jsonl", __DIR__)
    data = render(repo)

    case mode do
      :write -> File.write!(path, data)
      :check -> if data != File.read!(path), do: raise("release map differs from local tmux tags")
    end
  end
end
