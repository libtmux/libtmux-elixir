defmodule LibTmux.ReleaseMap do
  @moduledoc """
  Looks up native tmux names and flags in the source of exact upstream releases.

  Use `releases/1` to choose between releases and `lookup/2` to inspect a
  definition. A feature listed at 3.3 can predate the library's floor. The
  map keeps removals and flag argument changes between tagged releases.

      iex> LibTmux.ReleaseMap.releases({:command, "new-pane"})
      {:ok, ["3.7", "3.7a", "3.7b", "3.7c", "3.8", "3.8a", "3.8b"]}
      iex> {:ok, flag} = LibTmux.ReleaseMap.lookup("3.8", {:flag, "resize-pane", "-D"})
      iex> {flag.source, flag.argument}
      {"cmd-resize-pane.c", :optional}

  A definition identifies a source file and commit. For a format,
  `:availability` distinguishes the native format table from a literal name
  a command or mode adds to its own context. A name that only the native
  manual lists has availability `:documented`. `:build_conditions` records
  source guards on settings and in static format callbacks. For example,
  the value of `sixel_support` depends on the daemon's build. User formats,
  computed names absent from the manual and configurable command aliases depend
  on the caller or daemon.

  These pure functions read compiled data. Check a live daemon separately
  when a decision depends on its build, configuration or runtime state.
  """

  @typedoc "A native name, or a short flag scoped to one native command."
  @type subject ::
          {:command | :option | :hook | :format, String.t()}
          | {:flag, String.t(), String.t()}
  @typedoc "A named declaration in one exact release and its upstream source commit."
  @type definition :: %{
          required(:name) => String.t(),
          required(:source) => String.t(),
          required(:commit) => String.t(),
          required(:release) => String.t(),
          optional(:alias) => String.t() | nil,
          optional(:argument) => :none | :required | :optional,
          optional(:build_conditions) => [String.t()],
          optional(:availability) => :table | :contextual | :documented,
          optional(:contexts) => [String.t()]
        }
  @typedoc "A missing release, an unlisted name or flag, or malformed query input."
  @type reason :: :unknown_release | :unlisted | :invalid_subject

  @external_resource Path.expand("../../priv/tmux/release-map.jsonl", __DIR__)
  rows = @external_resource |> File.stream!() |> Enum.map(&JSON.decode!/1)
  @versions for [version, _commit] <- rows, do: version
  @pins Map.new(for [version, commit] <- rows, do: {version, commit})
  @order @versions |> Enum.with_index() |> Map.new()
  @kinds %{command: "command", option: "option", hook: "hook", format: "format"}
  @history Enum.reduce(rows, %{}, fn
             [version, kind, name, value], acc ->
               change = {Map.fetch!(@order, version), value}
               Map.update(acc, {kind, name}, [change], &[change | &1])

             [_version, _commit], acc ->
               acc
           end)
  @aliases (for [_version, "command", name, %{"alias" => other}] <- rows,
                is_binary(other),
                reduce: %{} do
              acc -> Map.update(acc, other, [name], &Enum.uniq([name | &1]))
            end)

  @doc "Lists the source releases in chronological order, including lettered patch releases."
  @spec releases() :: [String.t()]
  def releases, do: @versions

  @doc "Lists every indexed release that declares the subject."
  @spec releases(subject()) :: {:ok, [String.t()]} | {:error, :invalid_subject | :unlisted}
  def releases(subject) do
    with :ok <- validate(subject) do
      case Enum.filter(@versions, &match?({:ok, _}, lookup(&1, subject))) do
        [] -> {:error, :unlisted}
        versions -> {:ok, versions}
      end
    end
  end

  @doc """
  Looks up a command, flag, option, hook or format in one tagged release.

  Use the canonical command or the alias in its native command declaration.
  Native setting aliases resolve to the canonical option name. Spell flags with one
  leading dash, for example `{:flag, "split-window", "-l"}`. The flag's
  `:argument` reports what the native argument parser accepts. Value syntax
  and effects belong to the individual command. `:unlisted` means this
  release's source inventory has no matching entry.
  """
  @spec lookup(String.t(), subject()) :: {:ok, definition()} | {:error, reason()}
  def lookup(release, subject) do
    with {:ok, index} <- Map.fetch(@order, release),
         :ok <- validate(subject),
         {:ok, definition} <- definition(index, subject) do
      {:ok, Map.merge(definition, %{release: release, commit: Map.fetch!(@pins, release)})}
    else
      :error -> {:error, :unknown_release}
      error -> error
    end
  end

  defp validate({kind, name})
       when is_map_key(@kinds, kind) and is_binary(name) and byte_size(name) > 0,
       do: :ok

  defp validate({:flag, command, <<?-, flag>>})
       when is_binary(command) and byte_size(command) > 0 and
              (flag in ?a..?z or flag in ?A..?Z or flag in ?0..?9),
       do: :ok

  defp validate(_), do: {:error, :invalid_subject}

  defp definition(index, {:command, input}) do
    with {:ok, name, data} <- command(index, input) do
      {:ok, %{name: name, source: data["source"], alias: data["alias"]}}
    end
  end

  defp definition(index, {:flag, input, <<?-, flag>> = name}) do
    with {:ok, _, data} <- command(index, input),
         [_, rest] <- :binary.split(data["flags"], <<flag>>) do
      argument =
        case rest do
          "::" <> _ -> :optional
          ":" <> _ -> :required
          _ -> :none
        end

      {:ok, %{name: name, argument: argument, source: data["source"]}}
    else
      _ -> {:error, :unlisted}
    end
  end

  defp definition(index, {kind, name}) do
    case entry(@kinds[kind], name, index) do
      nil ->
        {:error, :unlisted}

      data ->
        found = %{
          name: data["canonical"] || name,
          source: data["source"],
          build_conditions: data["conditions"] || []
        }

        case data["availability"] do
          "documented" ->
            {:ok, Map.put(found, :availability, :documented)}

          "table" ->
            {:ok, Map.put(found, :availability, :table)}

          "contextual" ->
            {:ok, Map.merge(found, %{availability: :contextual, contexts: data["contexts"]})}

          nil ->
            {:ok, found}
        end
    end
  end

  defp command(index, input) do
    case entry("command", input, index) do
      nil ->
        Enum.find_value(Map.get(@aliases, input, []), {:error, :unlisted}, fn name ->
          case entry("command", name, index) do
            %{"alias" => ^input} = data -> {:ok, name, data}
            _ -> nil
          end
        end)

      data ->
        {:ok, input, data}
    end
  end

  defp entry(kind, name, index) do
    case Enum.find(Map.get(@history, {kind, name}, []), fn {from, _} -> from <= index end) do
      {_, data} -> data
      nil -> nil
    end
  end
end
