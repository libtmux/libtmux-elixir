defmodule LibTmux.Option do
  @moduledoc """
  Sets and reads tmux options through a one-shot server descriptor.

  Choose the server, a global option set or an exact session, window or
  pane reference. Built-in names, aliases, scopes and array keys use the
  connected daemon's table in `LibTmux.Settings`. A targeted command has
  the same incarnation check and check/use race as other one-shot actions.
  Keep the native `list-commands`, `if-shell`, `show-hooks`, and option
  commands unaliased for the operation.
  """

  alias LibTmux.{Command, Error, Ref, Server, Settings, SettingsTarget}
  alias LibTmux.Server.Probe
  alias LibTmux.Transport.OneShot

  @read_hook "after-show-options"

  @typedoc "The server, a global option set, an exact reference, or a session/window/pane observation."
  @type target ::
          :server
          | :global_session
          | :global_window
          | Ref.t()
          | LibTmux.Session.t()
          | LibTmux.Window.t()
          | LibTmux.Pane.t()
  @typedoc "An exact option name, or one array entry at the given index."
  @type key :: String.t() | {String.t(), 0..2_147_483_647}
  @typedoc "One budget for identity, metadata selection and the native command."
  @type timeout_option :: {:timeout, 1..600_000}
  @typedoc "Read locally, follow inheritance, or read the value from the parent."
  @type get_option :: timeout_option() | {:mode, :local | :effective | :inherited}

  @doc """
  Sets one option value, returning native command acknowledgement.

  Values are literal NUL-free bytes. tmux interprets each value using the
  option's type. Pass an indexed key for a built-in array option.
  """
  @spec set(Server.t(), target(), key(), binary(), [timeout_option()]) ::
          {:ok, OneShot.result()} | {:error, Error.t()}
  def set(server, target, key, value, options \\ []) do
    with {:ok, options} <- SettingsTarget.options(options, timeout: 5000),
         {:ok, name, index} <- key(key),
         :ok <- valid_value(value),
         {:ok, state} <- SettingsTarget.open(server, target, options[:timeout]),
         {:ok, native_key} <- native_key(state, name, index),
         :ok <- SettingsTarget.verify_target(state) do
      SettingsTarget.run(state, "set-option", state.flags ++ ["--", native_key, value])
    end
  end

  @doc "Sets one option value or raises `LibTmux.Error`."
  @spec set!(Server.t(), target(), key(), binary(), [timeout_option()]) :: OneShot.result()
  def set!(server, target, key, value, options \\ []) do
    case set(server, target, key, value, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  @doc """
  Reads one printed tmux value or returns `:unset`.

  The default `:local` reads only the chosen scope. `:effective` may use a
  parent value. `:inherited` reads the parent directly, even if the chosen
  scope has a local value. A server or global option set has no parent.
  An empty configured string is returned as `{:value, ""}`.

  The value has tmux's `show-options -v` representation. tmux 3.4 escapes
  some bytes, including variable-shaped dollars, in this output.
  An empty indexed response needs a second read to distinguish an absent entry.
  Conflicting observations return `:option_changed`. The
  [one-shot read hook rules](LibTmux.Server.html#module-one-shot-read-hooks)
  apply to `after-show-options`.
  """
  @spec get(Server.t(), target(), key(), [get_option()]) ::
          {:ok, :unset | {:value, binary()}} | {:error, Error.t()}
  def get(server, target, key, options \\ []) do
    with {:ok, options} <- SettingsTarget.options(options, timeout: 5000, mode: :local),
         :ok <- valid_mode(options[:mode]),
         {:ok, name, index} <- key(key),
         {:ok, state} <- SettingsTarget.open(server, target, options[:timeout]),
         {:ok, native_key} <- native_key(state, name, index),
         {:ok, read} <- read_scope(state, options[:mode]),
         :ok <- SettingsTarget.verify_target(state),
         {:ok, output} <- read_option(state, read, native_key, "-qv") do
      resolve_value(output, state, read, native_key, index)
    else
      :unset -> {:ok, :unset}
      {:error, _} = error -> error
    end
  end

  @doc "Reads one printed tmux value (`{:value, bytes}` or `:unset`) or raises `LibTmux.Error`."
  @spec get!(Server.t(), target(), key(), [get_option()]) :: :unset | {:value, binary()}
  def get!(server, target, key, options \\ []) do
    case get(server, target, key, options) do
      {:ok, value} -> value
      {:error, error} -> raise error
    end
  end

  defp key({name, index}) when index in 0..2_147_483_647, do: key(name, index)
  defp key({_name, _index}), do: SettingsTarget.error(:invalid_argument, [:option, :index])
  defp key(name), do: key(name, nil)

  defp key(name, index) when is_binary(name) and byte_size(name) in 1..128 do
    if Regex.match?(~r/\A(?:@[A-Za-z0-9_-]+|[a-z0-9-]+)\z/, name),
      do: {:ok, name, index},
      else: SettingsTarget.error(:invalid_argument, [:option, :name])
  end

  defp key(_name, _index), do: SettingsTarget.error(:invalid_argument, [:option, :name])

  defp valid_value(value) when is_binary(value) and byte_size(value) < 65_536 do
    if :binary.match(value, <<0>>) == :nomatch,
      do: :ok,
      else: SettingsTarget.error(:invalid_argument, [:option, :value])
  end

  defp valid_value(_value), do: SettingsTarget.error(:invalid_argument, [:option, :value])

  defp valid_mode(mode) when mode in [:local, :effective, :inherited], do: :ok
  defp valid_mode(_mode), do: SettingsTarget.error(:invalid_argument, [:mode])

  defp native_key(_state, "@" <> _ = name, nil), do: {:ok, name}

  defp native_key(state, name, index) do
    with {:ok, option} <- Settings.fetch_option(name, state.release),
         :ok <- SettingsTarget.scoped(state, option) do
      case {option.array?, index} do
        {false, nil} -> {:ok, option.name}
        {true, index} when is_integer(index) -> {:ok, "#{option.name}[#{index}]"}
        _ -> SettingsTarget.error(:invalid_argument, [:option, :index])
      end
    end
  end

  defp read_scope(%{flags: flags, target: target}, mode) when mode in [:local, :effective] do
    flags = if mode == :effective, do: ["-A" | flags], else: flags
    id = if is_struct(target, Ref), do: target.id
    {:ok, {flags, id}}
  end

  defp read_scope(state, :inherited) do
    with {:ok, flags, target} <- SettingsTarget.inherited(state),
         do: {:ok, {["-A" | flags], target}}
  end

  defp read_option(state, {flags, target}, key, representation) do
    read = Command.new("show-options", flags ++ [representation, "--", key])
    {command, proof} = Probe.read_command([read], @read_hook, target)

    with {:ok, %{stdout: output}} <- SettingsTarget.run(state, command),
         {:ok, value} <- Probe.read_reply(output, proof) do
      {:ok, value}
    else
      {:error, %Error{kind: :invalid_reply}} -> invalid_reply()
      error -> error
    end
  end

  # show-options -v prints the same newline for an empty and an absent
  # indexed entry. The whole array names each existing index and quotes
  # embedded newlines. A concurrent change between reads is observable.
  defp resolve_value("\n", state, read, key, index) when is_integer(index) do
    [name, _] = :binary.split(key, "[")

    with {:ok, body} <- read_option(state, read, name, "-q") do
      row =
        Enum.find(:binary.split(body, "\n", [:global]), fn line ->
          hd(:binary.split(line, " ")) in [key, key <> "*"]
        end)

      case row do
        nil -> {:ok, :unset}
        line when line == key <> " ''" or line == key <> "* ''" -> {:ok, {:value, ""}}
        _ -> {:error, %Error{kind: :option_changed, phase: :command, certainty: :observed}}
      end
    end
  end

  defp resolve_value(output, _state, _flags, _key, _index), do: read_value(output)

  defp read_value(""), do: {:ok, :unset}

  defp read_value(output) do
    size = byte_size(output) - 1

    case output do
      <<value::binary-size(^size), "\n">> -> {:ok, {:value, value}}
      _ -> invalid_reply()
    end
  end

  defp invalid_reply,
    do: {:error, %Error{kind: :invalid_option_reply, phase: :command, certainty: :observed}}
end
