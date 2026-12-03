defmodule LibTmuxWorkspace.Manifest do
  @moduledoc """
  A version 1 workspace. Session and window names are unique within their scope.
  Windows start with literal argv, an absolute directory and an optional environment overlay.
  """

  alias LibTmux.{Error, Wire}

  require Record

  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @max_bytes 131_072

  @enforce_keys [:sessions]
  defstruct [:sessions]

  @type window :: %{name: String.t(), argv: [String.t()], cwd: String.t(), env: map()}
  @type session :: %{name: String.t(), windows: [window()]}
  @type t :: %__MODULE__{sessions: [session()]}

  @doc "Decodes a bounded workspace and verifies every directory before planning or execution."
  @spec load(binary()) :: {:ok, t()} | {:error, Error.t()}
  def load(bytes) when is_binary(bytes) do
    with {:ok, value} <- Wire.decode(bytes, max_bytes: @max_bytes, max_nodes: 4096, max_list: 128) do
      try do
        object!(value, ["version", "sessions"], [])
        if value["version"] !== 1, do: invalid!(["version"], "expected version 1")
        sessions = named!(value["sessions"], ["sessions"], 16, &session!/2)
        {:ok, %__MODULE__{sessions: sessions}}
      rescue
        error in Error -> {:error, error}
      end
    end
  end

  @doc false
  @spec load_file(Path.t()) :: {:ok, t(), binary()} | {:error, Error.t()}
  def load_file(path) do
    with {:ok, bytes} <- read_file(path), {:ok, manifest} <- load(bytes) do
      {:ok, manifest, :crypto.hash(:sha256, bytes)}
    end
  end

  defp read_file(path) do
    result =
      with {:ok, %File.Stat{type: :regular}} <- File.stat(path, time: :posix),
           {:ok, result} <- File.open(path, [:read, :binary, :raw], &read_regular/1) do
        result
      end

    case result do
      {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
      :eof -> {:ok, ""}
      {:ok, %File.Stat{}} -> file_error(:not_regular)
      {:error, reason} -> file_error(reason)
    end
  end

  defp read_regular(file) do
    case :file.read_file_info(file, time: :posix) do
      {:ok, file_info(type: :regular)} -> :file.read(file, @max_bytes + 1)
      {:ok, _} -> {:error, :not_regular}
      {:error, _} = error -> error
    end
  end

  defp file_error(reason) do
    {:error,
     %Error{
       kind: :workspace_file_unavailable,
       phase: :validation,
       certainty: :no_write,
       details: %{reason: reason}
     }}
  end

  defp session!(value, path) do
    object!(value, ["name", "windows"], path)

    %{
      name: name!(value["name"], path),
      windows: named!(value["windows"], path ++ ["windows"], 32, &window!/2)
    }
  end

  defp window!(value, path) do
    object!(value, ["name", "argv", "cwd", "env"], path)
    argv = value["argv"]
    cwd = value["cwd"]
    env = Map.get(value, "env", %{})

    unless is_list(argv) and length(argv) in 1..64 and Enum.all?(argv, &bytes?/1) and
             hd(argv) != "" and not String.contains?(hd(argv), "="),
           do:
             invalid!(
               path ++ ["argv"],
               "expected 1..64 literal arguments and an executable name without ="
             )

    unless bytes?(cwd) and Path.type(cwd) == :absolute and File.dir?(cwd),
      do: invalid!(path ++ ["cwd"], "expected an existing absolute directory")

    unless is_map(env) and map_size(env) <= 32 and
             Enum.all?(env, fn {key, val} ->
               Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, key) and bytes?(val)
             end),
           do:
             invalid!(
               path ++ ["env"],
               "expected up to 32 environment variables with binary values"
             )

    %{name: name!(value["name"], path), argv: argv, cwd: cwd, env: env}
  end

  defp named!(values, path, limit, build) do
    unless is_list(values) and length(values) in 1..limit,
      do: invalid!(path, "expected 1..#{limit} entries")

    {items, _} =
      values
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {value, index}, seen ->
        item = build.(value, path ++ [index])

        if MapSet.member?(seen, item.name),
          do: invalid!(path ++ [index, "name"], "duplicate name")

        {item, MapSet.put(seen, item.name)}
      end)

    items
  end

  defp name!(value, path) do
    if is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_-]{0,63}\z/, value),
      do: value,
      else: invalid!(path ++ ["name"], "expected a 1..64 character session or window name")
  end

  defp bytes?(value),
    do: is_binary(value) and byte_size(value) <= 4096 and :binary.match(value, <<0>>) == :nomatch

  defp object!(value, allowed, path) do
    unless is_map(value), do: invalid!(path, "expected an object")

    case Map.keys(value) -- allowed do
      [] -> :ok
      [key | _] -> invalid!(path ++ [key], "unknown key")
    end
  end

  defp invalid!(path, reason),
    do:
      raise(Error,
        kind: :invalid_workspace,
        phase: :validation,
        certainty: :no_write,
        path: path,
        details: %{reason: reason}
      )
end
