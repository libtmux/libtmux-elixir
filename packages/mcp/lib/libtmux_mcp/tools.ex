defmodule LibTmuxMcp.Tools do
  @moduledoc false

  alias LibTmux.{Buffer, Error, Filter, Observation, Pane, Query, Ref, Schema, Snapshot}
  alias LibTmux.Action.CompletionError
  alias LibTmuxMcp.{Config, Message, PaneStream, Reference}
  alias LibTmuxWorkspace, as: Workspace
  alias LibTmuxWorkspace.Plan

  @workspace_timeout 10_000
  @max_rows 128
  @max_buffer_bytes 8192
  @query_entities ~w(session window window_link pane client)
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
        "Return session items with name and exact ref via projected Query. Use next_page with next_cursor.",
        server,
        true
      ),
      tool(
        "list_panes",
        "Return pane items with window_id, title and exact ref for a session. " <>
          "Use next_page with next_cursor. omitted_fields names omitted display fields.",
        Map.put(server, :session_ref, reference),
        true
      ),
      tool(
        "query_entities",
        "Run a bounded projected LibTmux.Query over session, window, window_link, pane or client. " <>
          "fields and output keys use snake_case; filter uses {version: 1, entity, where} " <>
          "with camelCase field keys. Oversized or non-UTF-8 strings return null in omitted_fields.",
        %{
          server_id: id,
          entity: %{type: "string", enum: @query_entities},
          fields: %{type: "array", items: %{type: "string"}, maxItems: 16},
          filter: %{type: "object"}
        },
        true,
        [:fields, :filter]
      ),
      tool(
        "capture_pane",
        "Return up to 8192 bytes of the current screen with its utf8 or base64 encoding.",
        Map.put(server, :pane_ref, reference),
        true
      ),
      tool(
        "buffer_list",
        "List tmux paste buffers with their names and byte sizes (up to 128 entries).",
        server,
        true
      ),
      tool(
        "buffer_get",
        "Read up to 8192 bytes from a named or top tmux paste buffer. " <>
          "Returns data, encoding (utf8 or base64), and size.",
        Map.put(server, :name, %{type: "string", minLength: 1, maxLength: 128}),
        true,
        [:name]
      ),
      tool(
        "buffer_set",
        "Load 1..8192 UTF-8 bytes into a named or default tmux paste buffer (requires allow_workspace_apply).",
        %{
          server_id: id,
          data: %{type: "string", minLength: 1, maxLength: @max_buffer_bytes},
          name: %{type: "string", minLength: 1, maxLength: 128}
        },
        false,
        [:name]
      ),
      tool(
        "next_page",
        "Pass the returned next_cursor as cursor with the same server_id. " <>
          "A null next_cursor marks the end.",
        Map.put(server, :cursor, id),
        true,
        [],
        false
      ),
      tool(
        "pane_stream_open",
        "Open a 60-second stream for a returned pane reference. " <>
          "Returns stream_id, sequence and the first screen sample.",
        Map.put(server, :pane_ref, reference),
        true,
        [],
        false
      ),
      tool(
        "pane_stream_read",
        "Pass the last consumed sequence as after_sequence. A null sample means unchanged. " <>
          "A gap covers skipped observed sequences. Changes between reads can be missed.",
        Map.put(stream, :after_sequence, %{type: "integer", minimum: 0}),
        true
      ),
      tool(
        "pane_stream_close",
        "Discard a retained pane stream. read_in_flight reports an already admitted read.",
        stream,
        false
      ),
      tool(
        "observation_open",
        "Attach a bounded read-only control-mode Observation (output_panes: :none, " <>
          "topology notifications only) to a returned session_ref. " <>
          "Returns observation_id, epoch and initial cursor.",
        Map.put(server, :session_ref, reference),
        true,
        [],
        false
      ),
      tool(
        "observation_read",
        "Read bounded control-mode events after after_cursor. " <>
          "A non-null gap reports dropped events when the ring buffer evicted older items.",
        %{
          server_id: id,
          observation_id: %{type: "string", minLength: 32, maxLength: 32},
          after_cursor: %{type: "integer", minimum: 0},
          limit: %{type: "integer", minimum: 1, maximum: 32}
        },
        true,
        [:limit]
      ),
      tool(
        "observation_close",
        "Stop and release a retained control-mode Observation.",
        %{
          server_id: id,
          observation_id: %{type: "string", minLength: 32, maxLength: 32}
        },
        false
      ),
      tool(
        "workspace_plan",
        "Return plan_id and proposed actions for a host-approved workspace on its server.",
        Map.put(server, :workspace_id, id),
        true,
        [],
        false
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
         query = Query.sessions() |> Query.select([:id, :name]) |> Query.budget(@snapshot_options)

         with {:ok, selection} <- Query.fetch(query, server) do
           page(id, spec, :session, selection, &session/1)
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
         query =
           Query.panes()
           |> Query.select([:id, :window_id, :title])
           |> Query.include([:window_link])
           |> Query.budget(@snapshot_options)

         with {:ok, snapshot} <- Query.snapshot(query, server),
              :ok <- Ref.validate(ref, snapshot.server_instance) do
           window_ids =
             snapshot
             |> Snapshot.window_links()
             |> Enum.filter(&(&1.session_id == ref.id))
             |> MapSet.new(& &1.window_id)

           if MapSet.size(window_ids) == 0 do
             {:error, %Error{kind: :not_found, phase: :validation, certainty: :no_write}}
           else
             panes =
               snapshot
               |> Snapshot.panes()
               |> Enum.filter(&MapSet.member?(window_ids, &1.window_id))

             page(id, spec, :pane, panes, &pane/1)
           end
         end
       end}
    end
  end

  def prepare(
        "query_entities",
        %{"server_id" => id, "entity" => entity_name} = args,
        config,
        _key
      )
      when entity_name in @query_entities do
    extra = Map.drop(args, ["server_id", "entity", "fields", "filter"])

    with true <- map_size(extra) == 0,
         {:ok, server, _spec} <- Config.server(config, id),
         entity <- String.to_existing_atom(entity_name),
         {:ok, query} <- build_query(entity, args) do
      {:work,
       fn ->
         with {:ok, selection, diag} <- Query.fetch_with_diagnostics(query, server) do
           case Enum.take(selection, @max_rows + 1) do
             items when length(items) <= @max_rows ->
               reply = %{
                 entity: entity_name,
                 commands: diag.commands,
                 items: Enum.map(items, &encode_entity(entity, &1))
               }

               if Message.tool_response_fits?({:ok, reply}) do
                 {:ok, reply}
               else
                 {:error, :result_limit}
               end

             _ ->
               {:error, :result_limit}
           end
         end
       end}
    else
      false -> {:error, :invalid_tool_or_arguments}
      {:error, _} = error -> error
    end
  end

  def prepare("buffer_list", %{"server_id" => id} = args, config, _key)
      when map_size(args) == 1 do
    with {:ok, server, _spec} <- Config.server(config, id) do
      {:work,
       fn ->
         with {:ok, buffers} <- Buffer.list(server, timeout: 5000) do
           items =
             buffers
             |> Enum.take(@max_rows)
             |> Enum.map(&%{name: &1.name, size: &1.size})

           reply = %{buffers: items, truncated: length(buffers) > @max_rows}

           if Message.tool_response_fits?({:ok, reply}) do
             {:ok, reply}
           else
             {:error, :result_limit}
           end
         end
       end}
    end
  end

  def prepare("buffer_get", %{"server_id" => id} = args, config, _key) do
    extra = Map.drop(args, ["server_id", "name"])

    with true <- map_size(extra) == 0,
         {:ok, server, _spec} <- Config.server(config, id),
         name <- Map.get(args, "name"),
         true <- is_nil(name) or valid_buffer_name?(name) do
      {:work,
       fn ->
         opts = [max_bytes: @max_buffer_bytes, timeout: 5000]
         opts = if name, do: Keyword.put(opts, :name, name), else: opts

         with {:ok, data} <- Buffer.get(server, opts) do
           {:ok, Map.put(Message.payload(data), :size, byte_size(data))}
         end
       end}
    else
      _ -> {:error, :invalid_tool_or_arguments}
    end
  end

  def prepare("buffer_set", %{"server_id" => id, "data" => data} = args, config, _key)
      when is_binary(data) do
    extra = Map.drop(args, ["server_id", "data", "name"])
    name = Map.get(args, "name")

    cond do
      map_size(extra) != 0 ->
        {:error, :invalid_tool_or_arguments}

      byte_size(data) not in 1..@max_buffer_bytes ->
        {:error, :invalid_tool_or_arguments}

      not (is_nil(name) or valid_buffer_name?(name)) ->
        {:error, :invalid_tool_or_arguments}

      true ->
        with {:ok, server, spec} <- Config.server(config, id) do
          if Config.may_apply?(spec) do
            {:work,
             fn ->
               opts = [max_bytes: @max_buffer_bytes, timeout: 5000]
               opts = if name, do: Keyword.put(opts, :name, name), else: opts

               with :ok <- Buffer.set(server, data, opts) do
                 {:ok, %{state: :stored, name: name, size: byte_size(data)}}
               end
             end}
          else
            {:error, :mutation_not_allowed}
          end
        end
    end
  end

  def prepare(
        "observation_open",
        %{"server_id" => id, "session_ref" => reference} = args,
        config,
        key
      )
      when map_size(args) == 2 do
    with {:ok, server, binding} <- stream_server(config, id),
         {:ok, ref} <- Reference.verify(key, {id, binding}, :session, reference) do
      {:observation_open,
       fn owner ->
         case Observation.start_link(
                server: server,
                session: ref,
                output_panes: :none,
                max_events: 128,
                max_bytes: 65_536
              ) do
           {:ok, obs} ->
             case Observation.register(obs, owner: owner) do
               {:ok, sub, cursor} ->
                 {:retain_observation,
                  %{
                    server_id: id,
                    binding: binding,
                    pid: obs,
                    sub: sub,
                    epoch: cursor.epoch,
                    cursor: cursor.cursor
                  }}

               {:error, error} ->
                 try do
                   Observation.stop(obs)
                 catch
                   :exit, _ -> :ok
                 end

                 {:error, error}
             end

           {:error, error} ->
             {:error, error}
         end
       end}
    end
  end

  def prepare(
        "observation_read",
        %{"server_id" => id, "observation_id" => token, "after_cursor" => after_cursor} = args,
        config,
        _key
      )
      when byte_size(token) == 32 and is_integer(after_cursor) and after_cursor >= 0 do
    extra = Map.drop(args, ["server_id", "observation_id", "after_cursor", "limit"])
    limit = Map.get(args, "limit", 16)

    if map_size(extra) == 0 and is_integer(limit) and limit in 1..32 do
      with {:ok, _server, binding} <- stream_server(config, id) do
        {:observation_read, id, binding, token, after_cursor, limit}
      end
    else
      {:error, :invalid_tool_or_arguments}
    end
  end

  def prepare(
        "observation_close",
        %{"server_id" => id, "observation_id" => token} = args,
        config,
        _key
      )
      when map_size(args) == 2 and byte_size(token) == 32 do
    with {:ok, _server, binding} <- stream_server(config, id),
         do: {:observation_close, id, binding, token}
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

  def read_observation(obs, token, after_cursor, limit) do
    case Observation.read(obs.pid, obs.sub, after: after_cursor, limit: limit, timeout: 0) do
      {:ok, batch} ->
        events =
          Enum.map(batch.events, fn ev ->
            base = %{
              epoch: ev.epoch,
              seq: ev.seq,
              kind: Atom.to_string(ev.kind),
              pane_id: ev.pane_id
            }

            if byte_size(ev.data) <= 1024 and String.valid?(ev.data) do
              Map.put(base, :data, ev.data)
            else
              Map.merge(base, %{data: nil, omitted_fields: ["data"]})
            end
          end)

        reply = %{
          observation_id: token,
          epoch: batch.epoch,
          cursor: batch.cursor,
          events: events,
          gap: batch.gap,
          status: Atom.to_string(batch.status)
        }

        if Message.tool_response_fits?({:ok, reply}) do
          {:observation_read, token, batch.cursor, reply}
        else
          {:error, :result_limit}
        end

      {:error, _} = error ->
        error
    end
  catch
    :exit, _reason -> {:error, :observation_unavailable}
  end

  def normalize({:error, %Error{} = error}), do: {:error, public_error(error)}

  def normalize({:error, %CompletionError{result: result}}) do
    {:error, %{error: :command_failed, outcome: result.outcome, certainty: result.certainty}}
  end

  def normalize(result), do: result

  defp tool(name, description, properties, read_only?, optional \\ [], idempotent? \\ nil) do
    required =
      properties
      |> Map.keys()
      |> Enum.reject(&(&1 in optional))
      |> Enum.sort()

    %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: properties,
        required: required,
        additionalProperties: false
      },
      annotations: %{
        readOnlyHint: read_only?,
        destructiveHint: not read_only?,
        idempotentHint: if(is_nil(idempotent?), do: read_only?, else: idempotent?),
        openWorldHint: false
      }
    }
  end

  defp build_query(entity, args) do
    query = Query.new(entity) |> Query.budget(@snapshot_options)
    known = Schema.fields(entity)

    with {:ok, query} <- apply_fields(query, Map.get(args, "fields"), known),
         {:ok, query} <- apply_filter(query, entity, Map.get(args, "filter")) do
      {:ok, query}
    end
  end

  defp apply_fields(query, nil, _known), do: {:ok, query}

  defp apply_fields(query, fields, known) when is_list(fields) and length(fields) in 1..16 do
    atoms =
      Enum.reduce_while(fields, {:ok, []}, fn name, {:ok, acc} ->
        case Enum.find(Map.keys(known), &(Atom.to_string(&1) == name)) do
          nil -> {:halt, {:error, :invalid_tool_or_arguments}}
          atom -> {:cont, {:ok, [atom | acc]}}
        end
      end)

    case atoms do
      {:ok, list} -> {:ok, Query.select(query, Enum.reverse(list))}
      error -> error
    end
  end

  defp apply_fields(_query, _fields, _known), do: {:error, :invalid_tool_or_arguments}

  defp apply_filter(query, _entity, nil), do: {:ok, query}

  defp apply_filter(query, entity, filter_map) when is_map(filter_map) do
    case Filter.from_wire(entity, filter_map, max_bytes: 8_192, max_depth: 8, max_nodes: 64) do
      {:ok, filter} -> {:ok, Query.where(query, filter)}
      {:error, _} = error -> error
    end
  end

  defp apply_filter(_query, _entity, _filter), do: {:error, :invalid_tool_or_arguments}

  defp encode_entity(entity, struct) do
    known = Schema.fields(entity)

    {encoded, omitted} =
      Enum.reduce(known, {%{}, []}, fn {field, _meta}, {acc, omitted} ->
        val = Map.get(struct, field)

        cond do
          val in [:unloaded, :unavailable] ->
            {Map.put(acc, field, Atom.to_string(val)), omitted}

          is_tuple(val) ->
            {Map.put(acc, field, Tuple.to_list(val)), omitted}

          is_binary(val) and (byte_size(val) > 1024 or not String.valid?(val)) ->
            {Map.put(acc, field, nil), [field | omitted]}

          true ->
            {Map.put(acc, field, val), omitted}
        end
      end)

    if omitted == [] do
      encoded
    else
      Map.put(encoded, :omitted_fields, Enum.reverse(omitted))
    end
  end

  defp valid_buffer_name?(name) do
    is_binary(name) and byte_size(name) in 1..128 and String.valid?(name) and
      not String.contains?(name, ["\0", "\t", "\n", "\r"])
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
    %{
      error: error.kind,
      phase: error.phase,
      certainty: error.certainty,
      hint: error_hint(error.kind)
    }
  end

  defp error_hint(:not_found),
    do: "Call list_sessions or query_entities to obtain a current target reference."

  defp error_hint(:stale_target),
    do: "The server restarted or the target changed; fetch a fresh reference."

  defp error_hint(:resource_limit),
    do: "Narrow the query with fields/filter or lower the requested payload size."

  defp error_hint(:invalid_filter),
    do: "Use the versioned portable Filter wire schema with whitelisted fields."

  defp error_hint(:invalid_command),
    do: "Check required arguments, bounds, and non-empty binary payloads."

  defp error_hint(_kind), do: "Inspect phase and certainty before retrying."
end
