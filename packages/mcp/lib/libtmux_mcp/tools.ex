defmodule LibTmuxMcp.Tools do
  @moduledoc false

  alias LibTmux.{Error, Pane, Ref, Server, Snapshot}
  alias LibTmux.Action.CompletionError
  alias LibTmuxMcp.{Config, Message, PaneStream, Reference}
  alias LibTmuxWorkspace, as: Workspace
  alias LibTmuxWorkspace.Plan

  @workspace_timeout 10_000
  @max_rows 128
  @snapshot_options [timeout: 5000, max_entities: 384, max_commands: 128, max_bytes: 262_144]

  def catalogue do
    id = %{type: "string"}
    server = %{server_id: id}
    stream = Map.put(server, :stream_id, %{type: "string", minLength: 32, maxLength: 32})

    reference = %{
      type: "object",
      properties: %{id: id, server_instance: id, token: id},
      required: ["id", "server_instance", "token"],
      additionalProperties: false
    }

    [
      tool(
        "list_servers",
        "Return approved server IDs, workspaces, and apply and stream permissions.",
        %{},
        true
      ),
      tool(
        "list_sessions",
        "Return session items with name and exact ref. Use next_page with next_cursor.",
        server
      ),
      tool(
        "list_panes",
        "Return pane items with window_id, title and exact ref for a session. " <>
          "Use next_page with next_cursor. omitted_fields names omitted display fields.",
        Map.put(server, :session_ref, reference)
      ),
      tool(
        "capture_pane",
        "Return up to 8192 bytes of the current screen with its utf8 or base64 encoding.",
        Map.put(server, :pane_ref, reference)
      ),
      tool(
        "next_page",
        "Pass the returned next_cursor as cursor with the same server_id. " <>
          "A null next_cursor marks the end.",
        Map.put(server, :cursor, id),
        true
      ),
      tool(
        "pane_stream_open",
        "Open a 60-second stream for a returned pane reference. " <>
          "Returns stream_id, sequence and the first screen sample.",
        Map.put(server, :pane_ref, reference)
      ),
      tool(
        "pane_stream_read",
        "Pass the last consumed sequence as after_sequence. A null sample means unchanged. " <>
          "A gap covers skipped observed sequences. Changes between reads can be missed.",
        Map.put(stream, :after_sequence, %{type: "integer", minimum: 0})
      ),
      tool(
        "pane_stream_close",
        "Discard a retained pane stream. read_in_flight reports an already admitted read.",
        stream
      ),
      tool(
        "workspace_plan",
        "Return plan_id and proposed actions for a host-approved workspace on its server.",
        Map.put(server, :workspace_id, id)
      ),
      tool(
        "workspace_apply",
        "Admit one application of a returned plan_id. Pass operation_id to operation_result.",
        Map.put(server, :plan_id, id),
        false
      ),
      tool(
        "operation_result",
        "Read the admitted operation's state, which is running, completed or failed. " <>
          "A failed operation includes certainty. " <>
          "A journal_error accompanies the outcome when the journal exceeds a limit.",
        Map.put(server, :operation_id, id),
        true
      )
    ]
  end

  def prepare("list_servers", args, config, _key) when args == %{} do
    servers =
      for {id, spec} <- Enum.sort(config.servers) do
        workspaces =
          for {name, %{"server" => ^id}} <- Enum.sort(config.workspaces), do: name

        %{
          id: id,
          allow_workspace_apply: Config.may_apply?(spec),
          allow_pane_streams: Config.may_stream?(spec),
          workspaces: workspaces
        }
      end

    {:reply, {:ok, %{servers: servers}}}
  end

  def prepare("list_sessions", %{"server_id" => id} = args, config, _key)
      when map_size(args) == 1 do
    with {:ok, server, spec} <- Config.server(config, id) do
      {:work,
       fn ->
         with {:ok, snapshot} <- Server.snapshot(server, @snapshot_options) do
           page(id, spec, :session, Snapshot.sessions(snapshot), &session/1)
         end
       end}
    end
  end

  def prepare("list_panes", %{"server_id" => id, "session_ref" => reference} = args, config, key)
      when map_size(args) == 2 do
    with {:ok, server, spec} <- Config.server(config, id),
         {:ok, ref} <- Reference.verify(key, {id, server_binding(spec)}, :session, reference) do
      {:work,
       fn ->
         with {:ok, snapshot} <- Server.snapshot(server, @snapshot_options),
              :ok <- Ref.validate(ref, snapshot.server_instance),
              {:ok, _session} <- Snapshot.fetch(snapshot, :session, ref.id) do
           page(id, spec, :pane, Snapshot.related(snapshot, :session, ref.id, :panes), &pane/1)
         end
       end}
    end
  end

  def prepare("capture_pane", %{"server_id" => id, "pane_ref" => reference} = args, config, key)
      when map_size(args) == 2 do
    with {:ok, server, spec} <- Config.server(config, id),
         {:ok, ref} <- Reference.verify(key, {id, server_binding(spec)}, :pane, reference) do
      {:work,
       fn ->
         with {:ok, screen} <- capture(server, ref) do
           {:ok, Message.screen(screen)}
         end
       end}
    end
  end

  def prepare("next_page", %{"server_id" => id, "cursor" => cursor} = args, config, _key)
      when map_size(args) == 2 and is_binary(cursor) do
    with {:ok, _server, spec} <- Config.server(config, id),
         do: {:page, id, server_binding(spec), cursor}
  end

  def prepare(
        "pane_stream_open",
        %{"server_id" => id, "pane_ref" => reference} = args,
        config,
        key
      )
      when map_size(args) == 2 do
    with {:ok, server, binding} <- stream_server(config, id),
         {:ok, ref} <- Reference.verify(key, {id, binding}, :pane, reference) do
      {:stream_open,
       fn ->
         with {:ok, screen} <- capture(server, ref) do
           {:retain_stream, PaneStream.new(id, binding, ref, screen)}
         end
       end}
    end
  end

  def prepare(
        "pane_stream_read",
        %{"server_id" => id, "stream_id" => token, "after_sequence" => after_sequence} = args,
        config,
        _key
      )
      when map_size(args) == 3 and byte_size(token) == 32 and is_integer(after_sequence) and
             after_sequence >= 0 do
    with {:ok, server, binding} <- stream_server(config, id) do
      {:stream_read, id, binding, server, token, after_sequence}
    end
  end

  def prepare(
        "pane_stream_close",
        %{"server_id" => id, "stream_id" => token} = args,
        config,
        _key
      )
      when map_size(args) == 2 and byte_size(token) == 32 do
    with {:ok, _server, binding} <- stream_server(config, id),
         do: {:stream_close, id, binding, token}
  end

  def prepare(
        "workspace_plan",
        %{"server_id" => id, "workspace_id" => workspace} = args,
        config,
        _key
      )
      when map_size(args) == 2 do
    with {:ok, server, spec} <- Config.server(config, id),
         {:ok, path} <- Config.workspace(config, id, workspace) do
      {:work,
       fn ->
         with {:ok, manifest, digest} <- Config.load_manifest(path),
              {:ok, plan} <- Workspace.plan(server, manifest, timeout: @workspace_timeout) do
           {:retain_plan,
            %{
              server_id: id,
              binding: server_binding(spec),
              workspace: workspace,
              digest: digest,
              plan: plan
            }, Plan.describe(plan)}
         end
       end}
    end
  end

  def prepare("workspace_apply", %{"server_id" => id, "plan_id" => plan} = args, config, _key)
      when map_size(args) == 2 and is_binary(plan) do
    with {:ok, server, spec} <- Config.server(config, id) do
      if Config.may_apply?(spec) do
        {:apply, id, server_binding(spec), plan, server, config}
      else
        {:error, :mutation_not_allowed}
      end
    end
  end

  def prepare(
        "operation_result",
        %{"server_id" => id, "operation_id" => operation} = args,
        config,
        _key
      )
      when map_size(args) == 2 and is_binary(operation) do
    with {:ok, _server, spec} <- Config.server(config, id),
         do: {:operation, id, server_binding(spec), operation}
  end

  def prepare(_, _, _, _), do: {:error, :invalid_tool_or_arguments}

  def capture(server, ref) do
    with {:ok, %{value: screen}} <-
           Pane.capture(server, ref, verify: :same_client, timeout: 5000, max_bytes: 8192),
         do: {:ok, screen}
  end

  def apply_workspace(server, plan) do
    case Workspace.apply(server, plan, timeout: @workspace_timeout) do
      {:ok, journal} ->
        {:ok, %{journal: Workspace.public_journal(journal)}}

      {:error, error, journal} ->
        {:error, Map.put(public_error(error), :journal, Workspace.public_journal(journal))}
    end
  end

  def normalize({:error, %Error{} = error}), do: {:error, public_error(error)}

  def normalize({:error, %CompletionError{result: result}}) do
    {:error, %{error: :command_failed, outcome: result.outcome, certainty: result.certainty}}
  end

  def normalize(result), do: result

  defp tool(name, description, properties, read_only? \\ nil) do
    specification = %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: properties,
        required: properties |> Map.keys() |> Enum.sort(),
        additionalProperties: false
      }
    }

    if is_nil(read_only?) do
      specification
    else
      Map.put(specification, :annotations, %{
        readOnlyHint: read_only?,
        destructiveHint: not read_only?
      })
    end
  end

  defp page(id, spec, entity, collection, mapper) do
    case Enum.take(collection, @max_rows + 1) do
      items when length(items) <= @max_rows ->
        {:retain_page,
         %{
           server_id: id,
           binding: server_binding(spec),
           entity: entity,
           rows: Enum.map(items, mapper)
         }}

      _ ->
        {:error, :result_limit}
    end
  end

  defp server_binding(spec), do: {spec["executable"], spec["socket"]}

  defp stream_server(config, id) do
    with {:ok, server, spec} <- Config.server(config, id) do
      if Config.may_stream?(spec),
        do: {:ok, server, server_binding(spec)},
        else: {:error, :stream_not_allowed}
    end
  end

  defp session(value) do
    display(%{ref: reference(value)}, :name, value.name)
  end

  defp pane(value) do
    display(%{window_id: value.window_id, ref: reference(value)}, :title, value.title)
  end

  defp reference(value), do: %{id: value.id, server_instance: value.server_instance}

  defp display(row, field, value) when is_binary(value) do
    if byte_size(value) <= 1024 and String.valid?(value) do
      Map.put(row, field, value)
    else
      Map.merge(row, %{field => nil, omitted_fields: [field]})
    end
  end

  defp display(row, field, _value), do: Map.put(row, field, nil)

  defp public_error(%Error{} = error) do
    %{error: error.kind, phase: error.phase, certainty: error.certainty}
  end
end
