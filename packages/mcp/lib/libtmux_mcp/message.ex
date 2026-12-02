defmodule LibTmuxMcp.Message do
  @moduledoc false

  alias LibTmux.Wire

  @version "2025-11-25"
  @max_frame 65_536
  @max_id 9_007_199_254_740_991

  def screen(screen) do
    if String.valid?(screen) do
      %{encoding: "utf8", screen: screen}
    else
      %{encoding: "base64", screen: Base.encode64(screen)}
    end
  end

  def max_frame, do: @max_frame

  def decode(line) do
    case Wire.decode(line, max_bytes: @max_frame, max_depth: 16, max_nodes: 2048) do
      {:ok, %{"jsonrpc" => "2.0", "method" => method} = map} when is_binary(method) ->
        params = Map.get(map, "params", %{})

        case Map.fetch(map, "id") do
          :error -> {:notification, method, params}
          {:ok, id} -> if valid_id?(id), do: {:request, id, method, params}, else: :invalid
        end

      {:ok, _} ->
        :invalid

      {:error, _} ->
        :parse_error
    end
  end

  def initialize do
    %{
      protocolVersion: @version,
      serverInfo: %{name: "libtmux_mcp", version: to_string(Application.spec(:libtmux_mcp, :vsn))},
      capabilities: %{tools: %{}},
      instructions:
        "Start with list_servers, then list_sessions and list_panes. " <>
          "Copy returned references. Workspace applies require host permission."
    }
  end

  def result(id, value), do: frame(id, %{result: value})

  def error(id, code, message), do: frame(id, %{error: %{code: code, message: message}})

  def tool({:ok, value}) do
    %{content: [%{type: "text", text: JSON.encode!(value)}]}
  end

  def tool({:error, reason}) when is_atom(reason), do: tool({:error, %{error: reason}})

  def tool({:error, reason}) do
    %{isError: true, content: [%{type: "text", text: JSON.encode!(reason)}]}
  end

  defp frame(id, fields) do
    encoded = fields |> Map.merge(%{jsonrpc: "2.0", id: id}) |> JSON.encode!()

    if byte_size(encoded) <= @max_frame do
      [encoded, "\n"]
    else
      error(id, -32001, "Response limit exceeded")
    end
  end

  defp valid_id?(id) when is_integer(id), do: id in -@max_id..@max_id
  defp valid_id?(id) when is_binary(id), do: byte_size(id) <= 128
  defp valid_id?(_), do: false
end
