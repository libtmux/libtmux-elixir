defmodule LibTmuxMcp.Message do
  @moduledoc false

  alias LibTmux.Wire

  @version "2025-11-25"
  @max_frame 65_536
  @max_id 9_007_199_254_740_991
  @max_id_bytes 128
  @largest_response_id :binary.copy(<<0>>, @max_id_bytes)

  def screen(screen) do
    if String.valid?(screen) do
      %{encoding: "utf8", screen: screen}
    else
      %{encoding: "base64", screen: Base.encode64(screen)}
    end
  end

  def payload(bytes) do
    if String.valid?(bytes) do
      %{encoding: "utf8", data: bytes}
    else
      %{encoding: "base64", data: Base.encode64(bytes)}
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
          "Decode tool payloads from result.content[0].text and check result.isError. " <>
          "Copy returned references. Workspace applies require host permission."
    }
  end

  def result(id, value), do: frame(id, %{result: value})

  def error(id, code, message), do: frame(id, %{error: %{code: code, message: message}})

  def tool({:ok, value}) do
    %{content: [%{type: "text", text: JSON.encode!(value)}]}
  end

  def tool({:error, reason}) when is_atom(reason),
    do: tool({:error, %{error: reason, hint: atom_hint(reason)}})

  def tool({:error, reason}) do
    %{isError: true, content: [%{type: "text", text: JSON.encode!(reason)}]}
  end

  def tool_frame(id, result), do: checked_frame(id, %{result: tool(result)})

  def tool_response_fits?(result) do
    # Reserve six JSON bytes for each byte of a fully escaped request ID.
    match?({:ok, _}, tool_frame(@largest_response_id, result))
  end

  defp frame(id, fields) do
    case checked_frame(id, fields) do
      {:ok, frame} -> frame
      {:error, :response_limit} -> error(id, -32001, "Response limit exceeded")
    end
  end

  defp checked_frame(id, fields) do
    encoded = fields |> Map.merge(%{jsonrpc: "2.0", id: id}) |> JSON.encode!()
    frame = [encoded, "\n"]
    if IO.iodata_length(frame) <= @max_frame, do: {:ok, frame}, else: {:error, :response_limit}
  end

  defp valid_id?(id) when is_integer(id), do: id in -@max_id..@max_id
  defp valid_id?(id) when is_binary(id), do: byte_size(id) <= @max_id_bytes
  defp valid_id?(_), do: false

  defp atom_hint(:busy), do: "Wait for an in-flight worker to finish before retrying."
  defp atom_hint(:retention_limit), do: "Close unused streams, observations, or wait for expiry."
  defp atom_hint(:result_limit), do: "Narrow fields/filter or lower the requested limit."
  defp atom_hint(:cursor_unavailable), do: "Re-run the listing tool to obtain a fresh cursor."
  defp atom_hint(:stream_unavailable), do: "Open a new pane stream from a fresh pane_ref."

  defp atom_hint(:stream_not_allowed),
    do: "Enable allow_pane_streams for this server in the host config."

  defp atom_hint(:observation_unavailable), do: "Open a new Observation from a fresh session_ref."

  defp atom_hint(:mutation_not_allowed),
    do: "Enable allow_workspace_apply for this server in the host config."

  defp atom_hint(:invalid_tool_or_arguments),
    do: "Check the tool inputSchema for required keys, types, and bounds."

  defp atom_hint(:plan_unavailable), do: "Call workspace_plan to obtain a current plan_id."

  defp atom_hint(:operation_unavailable),
    do: "Pass an operation_id returned by workspace_apply in this session."

  defp atom_hint(:already_admitted),
    do: "Use operation_result to check the already admitted operation."

  defp atom_hint(:stream_cursor_invalid),
    do: "Pass an after_sequence less than or equal to the latest returned sequence."

  defp atom_hint(_reason), do: "Inspect arguments, permissions, and server state before retrying."
end
