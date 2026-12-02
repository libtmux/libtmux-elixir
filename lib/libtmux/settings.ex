defmodule LibTmux.Settings do
  @moduledoc """
  Lists and looks up built-in tmux options and hooks by release.

  The catalogues come from the pinned upstream option tables returned by
  `sources/0`. Omit the release to use the newest table. Lists and lookups
  perform no I/O. To describe a connected daemon, choose its reported release.
  """

  alias LibTmux.Error

  @typedoc "A tmux option or hook scope."
  @type scope :: :server | :session | :window | :pane
  @typedoc "A built-in option's value category."
  @type value_type :: :string | :number | :flag | :choice | :colour | :style | :key | :command

  @typedoc "A canonical option name, its scopes, and its value shape."
  @type option :: %{
          name: String.t(),
          scopes: [scope()],
          type: value_type(),
          array?: boolean(),
          choices: [String.t()]
        }

  @typedoc "A hook name and the scopes where its command array can be set."
  @type hook :: %{
          name: String.t(),
          scopes: [scope()],
          kind: :after_command | :event
        }

  @typedoc "The upstream revision and SHA-256 of its option table."
  @type source :: %{release: String.t(), revision: String.t(), sha256: String.t()}

  @table Path.expand("../../priv/tmux/settings.json", __DIR__)
  @external_resource @table
  @records @table |> File.read!() |> JSON.decode!()
  @latest List.last(@records)["source"]["release"]
  @scopes %{"server" => :server, "session" => :session, "window" => :window, "pane" => :pane}
  @types %{
    "string" => :string,
    "number" => :number,
    "flag" => :flag,
    "choice" => :choice,
    "colour" => :colour,
    "style" => :style,
    "key" => :key,
    "command" => :command
  }
  @hook_kinds %{"after_command" => :after_command, "event" => :event}

  @sources (for %{"source" => source} <- @records do
              %{
                release: source["release"],
                revision: source["revision"],
                sha256: source["sha256"]
              }
            end)

  @catalogues Map.new(@records, fn row ->
                options =
                  Enum.map(row["options"], fn option ->
                    %{
                      name: option["name"],
                      scopes: Enum.map(option["scopes"], &Map.fetch!(@scopes, &1)),
                      type: Map.fetch!(@types, option["type"]),
                      array?: option["array"],
                      choices: option["choices"]
                    }
                  end)

                hooks =
                  Enum.map(row["hooks"], fn hook ->
                    %{
                      name: hook["name"],
                      scopes: Enum.map(hook["scopes"], &Map.fetch!(@scopes, &1)),
                      kind: Map.fetch!(@hook_kinds, hook["kind"])
                    }
                  end)

                option_index = Map.new(options, &{&1.name, &1})

                aliases =
                  Map.new(row["aliases"], fn {alternate, canonical} ->
                    {alternate, Map.fetch!(option_index, canonical)}
                  end)

                {row["source"]["release"],
                 %{
                   options: options,
                   hooks: hooks,
                   option: Map.merge(option_index, aliases),
                   hook: Map.new(hooks, &{&1.name, &1})
                 }}
              end)

  @doc "Returns the pinned sources in release order."
  @spec sources() :: [source()]
  def sources, do: @sources

  @doc "Lists built-in options in canonical name order."
  @spec options(String.t()) :: {:ok, [option()]} | {:error, Error.t()}
  def options(release \\ @latest), do: list(release, :options)

  @doc "Lists built-in hooks in name order."
  @spec hooks(String.t()) :: {:ok, [hook()]} | {:error, Error.t()}
  def hooks(release \\ @latest), do: list(release, :hooks)

  @doc """
  Looks up a built-in option by exact name or an upstream alias.

      iex> alias LibTmux.Settings
      iex> {:ok, option} = Settings.fetch_option("history-limit", "3.3")
      iex> {option.scopes, option.type}
      {[:session], :number}

  User options and abbreviations return an error.
  """
  @spec fetch_option(String.t(), String.t()) :: {:ok, option()} | {:error, Error.t()}
  def fetch_option(name, release \\ @latest), do: fetch(release, :option, name)

  @doc """
  Looks up a built-in hook by exact name.

      iex> alias LibTmux.Settings
      iex> {:ok, hook} = Settings.fetch_hook("pane-died", "3.8")
      iex> {hook.scopes, hook.kind}
      {[:window, :pane], :event}
  """
  @spec fetch_hook(String.t(), String.t()) :: {:ok, hook()} | {:error, Error.t()}
  def fetch_hook(name, release \\ @latest), do: fetch(release, :hook, name)

  defp list(release, kind) do
    with {:ok, catalogue} <- catalogue(release), do: {:ok, Map.fetch!(catalogue, kind)}
  end

  defp fetch(release, kind, name) when is_binary(name) do
    with {:ok, catalogue} <- catalogue(release) do
      case Map.fetch(Map.fetch!(catalogue, kind), name) do
        {:ok, entry} -> {:ok, entry}
        :error -> error(:not_found, [kind, :name])
      end
    end
  end

  defp fetch(_release, kind, _name), do: error(:invalid_argument, [kind, :name])

  defp catalogue(release) do
    case Map.fetch(@catalogues, release) do
      {:ok, catalogue} -> {:ok, catalogue}
      :error -> error(:unsupported_release, [:release])
    end
  end

  defp error(kind, path), do: {:error, %Error{kind: kind, certainty: :no_write, path: path}}
end
