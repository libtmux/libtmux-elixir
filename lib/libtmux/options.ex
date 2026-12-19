defmodule LibTmux.Options do
  @moduledoc false

  alias LibTmux.Error

  def keyword(options) do
    if Keyword.keyword?(options),
      do: :ok,
      else: invalid([:options], "expected a keyword list")
  end

  def known(options, allowed) do
    case Keyword.keys(options) -- allowed do
      [] -> :ok
      [key | _] -> invalid([:options, key], "unknown option")
    end
  end

  def unique_validate(options, defaults) do
    with true <- Keyword.keyword?(options),
         true <- length(options) == map_size(Map.new(options)),
         {:ok, validated} <- Keyword.validate(options, defaults) do
      {:ok, validated}
    else
      _ -> {:error, :invalid_options}
    end
  end

  def timeout(value) when is_integer(value) and value in 1..600_000, do: {:ok, value}

  def timeout(_value),
    do: invalid([:options, :timeout], "expected an integer timeout in 1..600000ms")

  def path?(value),
    do:
      is_binary(value) and Path.type(value) == :absolute and
        :binary.match(value, <<0>>) == :nomatch

  def env_map?(value) do
    is_map(value) and
      Enum.all?(value, fn {key, entry} -> is_binary(key) and is_binary(entry) end)
  end

  def invalid(path, reason) do
    {:error,
     %Error{
       kind: :invalid_command,
       phase: :validation,
       certainty: :no_write,
       path: path,
       details: %{reason: reason}
     }}
  end
end
