defmodule LibTmuxMcp.Config do
  @moduledoc false

  alias LibTmux.{Server, Wire}

  @max_config 16_384
  @check_ms 2000

  def check_ms, do: @check_ms

  def startup(path) do
    task = Task.async(fn -> load(path) end)

    case Task.yield(task, @check_ms) do
      {:ok, result} ->
        result

      {:exit, _reason} ->
        {:error, :authorization_failed}

      nil ->
        Task.ignore(task)
        Process.exit(task.pid, :kill)
        {:error, :authorization_timeout}
    end
  end

  def load(path) do
    with {:ok, bytes} <- read(path, @max_config),
         {:ok, %{"servers" => servers} = config} <-
           Wire.decode(bytes, max_bytes: @max_config, max_depth: 6, max_nodes: 256),
         true <- Map.keys(config) -- ["servers", "workspaces"] == [],
         :ok <- validate_entries(servers, &server?/1),
         workspaces = Map.get(config, "workspaces", %{}),
         :ok <- validate_entries(workspaces, &workspace?(&1, servers)) do
      {:ok, %{servers: servers, workspaces: workspaces}}
    else
      _ -> {:error, :invalid_host_config}
    end
  end

  def load_manifest(path) do
    case LibTmuxWorkspace.load_file(path) do
      {:error, %{kind: :workspace_file_unavailable}} -> {:error, :host_file_unavailable}
      result -> result
    end
  end

  def server(config, id) do
    case Map.fetch(config.servers, id) do
      {:ok, spec} -> {:ok, descriptor(spec), spec}
      :error -> {:error, :server_not_allowed}
    end
  end

  def workspace(config, server, id) do
    case Map.get(config.workspaces, id) do
      %{"server" => ^server, "manifest" => path} -> {:ok, path}
      _ -> {:error, :workspace_not_allowed}
    end
  end

  def may_apply?(spec), do: spec["allow_workspace_apply"] == true
  def may_stream?(spec), do: spec["allow_pane_streams"] == true

  defp descriptor(%{"executable" => executable, "socket" => socket}) do
    Server.new(executable: executable, socket: socket, env: %{})
  end

  defp validate_entries(entries, predicate) when is_map(entries) and map_size(entries) <= 16 do
    if Enum.all?(entries, fn {key, value} -> identifier?(key) and predicate.(value) end),
      do: :ok,
      else: :error
  end

  defp validate_entries(_, _), do: :error

  defp server?(%{"executable" => executable, "socket" => socket} = entry) do
    Map.keys(entry) -- ["executable", "socket", "allow_workspace_apply", "allow_pane_streams"] ==
      [] and
      absolute?(executable) and absolute?(socket) and
      is_boolean(Map.get(entry, "allow_workspace_apply", false)) and
      is_boolean(Map.get(entry, "allow_pane_streams", false))
  end

  defp server?(_), do: false

  defp workspace?(%{"server" => server, "manifest" => path} = entry, servers),
    do: map_size(entry) == 2 and Map.has_key?(servers, server) and absolute?(path)

  defp workspace?(_, _), do: false

  defp identifier?(value) when is_binary(value) and byte_size(value) in 1..48,
    do: value =~ ~r/\A[A-Za-z0-9_-]+\z/

  defp identifier?(_), do: false

  defp absolute?(<<"/", _::binary>> = path),
    do: byte_size(path) <= 4096 and :binary.match(path, <<0>>) == :nomatch

  defp absolute?(_), do: false

  defp read(path, limit) do
    with true <- absolute?(path),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= limit <- File.stat(path),
         {:ok, {:ok, bytes}} when byte_size(bytes) <= limit <-
           File.open(path, [:read, :binary, :raw], &:file.read(&1, limit + 1)) do
      {:ok, bytes}
    else
      _ -> {:error, :host_file_unavailable}
    end
  end
end
