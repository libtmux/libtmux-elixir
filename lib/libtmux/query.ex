defmodule LibTmux.Query do
  @moduledoc """
  Explicit immutable query plan for projected one-shot tmux reads.

  Building a query performs no I/O. Execution happens only when `fetch/3`,
  `fetch!/3`, `snapshot/3`, `snapshot!/3`, or `fetch_with_diagnostics/3` is
  called. Single-entity populated queries read server identity and every
  requested field in one `list-*` command, cutting a typical 1-pane read from
  13 commands to 1 command while preserving `LibTmux.Capture` escaped-v1
  decoding, bounded overflow fallbacks, and `LibTmux.Snapshot` coverage checks.

  ## Examples

  ```elixir
  alias LibTmux.{Query, Server}

  Server.with_owned(fn server ->
    Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})

    panes =
      Query.panes()
      |> Query.select([:id, :active, :current_command])
      |> Query.where(active: true)
      |> Query.fetch!(server)

    [%{active: true}] = Enum.to_list(panes)
  end)
  ```

  ## Guarantees and limits

  - Only requested fields (plus fields and relations required by `where/2` and
    `include/2`) are declared loaded on the resulting `LibTmux.Snapshot`.
    Reading an unselected field returns `:unloaded`; filtering on it raises
    `:field_not_loaded`.
  - Free-form text fields and client names always use `escaped_v1` row framing
    so tabs, newlines, backslashes, and control bytes cannot corrupt columns;
    invalid UTF-8 bytes are rejected with `:invalid_encoding`.
  - Populated multi-entity queries verify identical `{pid, start_time}` and
    `/proc` server incarnation across responses and check foreign-key
    consistency in `Snapshot.new/2`; inconsistent observations retry up to
    `attempts` (default `2`) within the shared deadline and byte/command
    budgets.
  - Empty listings run one follow-up identity probe (2 commands total) to
    confirm the server exists and establish `server_instance`.
  - If an overflow fallback's ID listing itself exceeds `max_response_bytes`,
    the query returns `:resource_limit` (`:stdout_bytes`) without partial rows.
  """

  alias LibTmux.{
    Capture,
    Codec,
    Command,
    Deadline,
    Error,
    Filter,
    ProcessIdentity,
    Schema,
    Selection,
    Server,
    Snapshot
  }

  alias LibTmux.Capture.Row
  alias LibTmux.Server.Probe

  @enforce_keys [:entity]
  defstruct entity: nil,
            fields: nil,
            include: [],
            filters: [],
            budgets: []

  @typedoc "An immutable projected query plan over one root entity."
  @type t :: %__MODULE__{
          entity: Schema.entity(),
          fields: [atom()] | nil,
          include: [Schema.entity()],
          filters: [Filter.t()],
          budgets: [Capture.option()]
        }

  @typedoc "A bounded overflow fallback triggered during query execution."
  @type fallback :: %{
          attempt: 1..3,
          entity: Schema.entity(),
          fields: [atom()],
          reason: :stdout_bytes | :total_bytes
        }

  @typedoc "Execution diagnostics returned by `fetch_with_diagnostics/3`."
  @type diagnostics :: %{
          commands: non_neg_integer(),
          bytes: non_neg_integer(),
          attempts: pos_integer(),
          fallbacks: [fallback()]
        }

  @doc "Creates a query plan for the given entity atom or observation module."
  @spec new(Schema.entity_selector()) :: t()
  def new(entity), do: %__MODULE__{entity: Schema.entity(entity)}

  @doc "Creates a query plan rooted at `:session`."
  @spec sessions() :: t()
  def sessions, do: new(:session)

  @doc "Creates a query plan rooted at `:window`."
  @spec windows() :: t()
  def windows, do: new(:window)

  @doc "Creates a query plan rooted at `:window_link`."
  @spec window_links() :: t()
  def window_links, do: new(:window_link)

  @doc "Creates a query plan rooted at `:pane`."
  @spec panes() :: t()
  def panes, do: new(:pane)

  @doc "Creates a query plan rooted at `:client`."
  @spec clients() :: t()
  def clients, do: new(:client)

  @doc """
  Projects specific fields on the query's root entity.

  `:id` is always retained. Requesting `:attached` on `:session` automatically
  includes `:attached_count`, and `:id` on `:window_link` automatically includes
  `:session_id`, `:window_id`, and `:index`, to match `LibTmux.Snapshot`
  coverage rules.
  """
  @spec select(t(), [atom()]) :: t()
  def select(%__MODULE__{entity: entity} = query, fields) when is_list(fields) do
    known = Schema.fields(entity)

    Enum.each(fields, fn field ->
      unless is_atom(field) and Map.has_key?(known, field),
        do: raise(ArgumentError, "unknown field #{inspect(field)} for #{inspect(entity)}")
    end)

    fields =
      if entity == :session and :attached in fields,
        do: Enum.uniq([:id, :attached_count | fields]),
        else: Enum.uniq([:id | fields])

    %{query | fields: fields}
  end

  @doc "Includes additional entities in the fetched snapshot with all their fields."
  @spec include(t(), [Schema.entity_selector()]) :: t()
  def include(%__MODULE__{} = query, entities) when is_list(entities) do
    normalized = Enum.map(entities, &Schema.entity/1)
    %{query | include: Enum.uniq(query.include ++ normalized)}
  end

  @doc """
  Attaches validated `LibTmux.Filter` criteria to the query plan.

  Referenced fields and relations are automatically pulled into the projection
  plan, and the full filter is evaluated locally against the captured snapshot.
  Raises `LibTmux.Error` on invalid filter criteria.
  """
  @spec where(t(), Filter.input()) :: t()
  def where(%__MODULE__{entity: entity} = query, criteria) do
    filter = Filter.new!(entity, criteria)
    %{query | filters: query.filters ++ [filter]}
  end

  @doc """
  Merges capture-compatible budget options (`:timeout`, `:deadline`, `:attempts`, `:max_*`).

  Passing `:deadline` clears a previously stored `:timeout` and vice versa.
  Raises `ArgumentError` on unknown keys or invalid values.
  """
  @spec budget(t(), [Capture.option()]) :: t()
  def budget(%__MODULE__{} = query, options) when is_list(options) do
    merged = merge_budget_options(query.budgets, options)
    _validated = validate_budgets!(merged)
    %{query | budgets: merged}
  end

  @doc """
  Executes the query and returns the projected `LibTmux.Snapshot`.

  `where/2` filters pull their required fields and relations into the snapshot
  coverage, but are not applied to filter the returned snapshot graph; use
  `fetch/3` or `fetch_with_diagnostics/3` to receive the filtered `Selection`.
  """
  @spec snapshot(t(), Server.t(), [Capture.option()]) :: {:ok, Snapshot.t()} | {:error, Error.t()}
  def snapshot(%__MODULE__{} = query, %Server{} = server, options \\ []) do
    {status, value, _diag} = execute_snapshot(query, server, options)
    {status, value}
  end

  @doc "Executes the query and returns the projected `LibTmux.Snapshot` or raises `LibTmux.Error`."
  @spec snapshot!(t(), Server.t(), [Capture.option()]) :: Snapshot.t()
  def snapshot!(%__MODULE__{} = query, %Server{} = server, options \\ []) do
    case snapshot(query, server, options) do
      {:ok, snap} -> snap
      {:error, error} -> raise error
    end
  end

  @doc "Executes the query and returns the filtered root `LibTmux.Selection`."
  @spec fetch(t(), Server.t(), [Capture.option()]) ::
          {:ok, Selection.t()} | {:error, Error.t()}
  def fetch(%__MODULE__{} = query, %Server{} = server, options \\ []) do
    case fetch_with_diagnostics(query, server, options) do
      {:ok, selection, _diag} -> {:ok, selection}
      {:error, error, _diag} -> {:error, error}
    end
  end

  @doc "Executes the query and returns the filtered root `LibTmux.Selection` or raises `LibTmux.Error`."
  @spec fetch!(t(), Server.t(), [Capture.option()]) :: Selection.t()
  def fetch!(%__MODULE__{} = query, %Server{} = server, options \\ []) do
    case fetch(query, server, options) do
      {:ok, selection} -> selection
      {:error, error} -> raise error
    end
  end

  @doc "Executes the query and returns the filtered `LibTmux.Selection` with work diagnostics."
  @spec fetch_with_diagnostics(t(), Server.t(), [Capture.option()]) ::
          {:ok, Selection.t(), diagnostics()} | {:error, Error.t(), diagnostics()}
  def fetch_with_diagnostics(%__MODULE__{} = query, %Server{} = server, options \\ []) do
    case execute_snapshot(query, server, options) do
      {:ok, snap, diag} ->
        selection =
          Enum.reduce(query.filters, Selection.new(snap, query.entity), fn filter, sel ->
            Selection.where(sel, filter)
          end)

        {:ok, selection, diag}

      {:error, error, diag} ->
        {:error, error, diag}
    end
  end

  defp execute_snapshot(%__MODULE__{} = query, %Server{} = server, options) do
    merged = merge_budget_options(query.budgets, options)
    opts = validate_budgets!(merged)

    deadline =
      Keyword.get_lazy(opts, :deadline, fn ->
        Deadline.new(Keyword.get(opts, :timeout, 5000))
      end)

    plan = compile_plan(query)

    state = %{
      server: server,
      deadline: deadline,
      options: Map.new(opts),
      commands: 0,
      bytes: 0,
      rows: 0,
      attempts: 0,
      fallbacks: [],
      daemon: nil,
      instance: nil
    }

    attempt(plan, state, 1)
  end

  defp merge_budget_options(base, override) do
    if Keyword.has_key?(override, :deadline) and Keyword.has_key?(override, :timeout),
      do: raise(ArgumentError, "pass a deadline or timeout, not both")

    base =
      cond do
        Keyword.has_key?(override, :deadline) -> Keyword.delete(base, :timeout)
        Keyword.has_key?(override, :timeout) -> Keyword.delete(base, :deadline)
        true -> base
      end

    Keyword.merge(base, override)
  end

  defp validate_budgets!(options) do
    if Keyword.has_key?(options, :deadline) and Keyword.has_key?(options, :timeout),
      do: raise(ArgumentError, "pass a deadline or timeout, not both")

    opts =
      Keyword.validate!(options, [
        :deadline,
        :timeout,
        attempts: 2,
        max_entities: 1024,
        max_commands: 512,
        max_bytes: 8_388_608,
        max_response_bytes: 65_536
      ])

    unless opts[:attempts] in 1..3 and
             Enum.all?([:max_entities, :max_commands, :max_bytes, :max_response_bytes], fn key ->
               is_integer(opts[key]) and opts[key] > 0
             end),
           do:
             raise(
               ArgumentError,
               "query budgets must be positive integers; attempts must be 1..3"
             )

    opts
  end

  defp compile_plan(%__MODULE__{entity: root, fields: fields, include: include, filters: filters}) do
    root_fields =
      case fields do
        nil -> wire_fields(root)
        list -> normalize_fields(root, list)
      end

    plan = %{root => MapSet.new(root_fields)}

    plan =
      Enum.reduce(include, plan, fn entity, acc ->
        Map.update(acc, entity, MapSet.new(wire_fields(entity)), & &1)
      end)

    plan =
      Enum.reduce(filters, plan, fn filter, acc ->
        deps = Filter.dependencies(filter)

        acc =
          Enum.reduce(deps.entities, acc, fn entity, state ->
            Map.update(state, entity, MapSet.new([:id]), & &1)
          end)

        Enum.reduce(deps.fields, acc, fn {entity, needed}, state ->
          expanded = normalize_fields(entity, MapSet.to_list(needed))

          Map.update(
            state,
            entity,
            MapSet.new([:id | expanded]),
            &MapSet.union(&1, MapSet.new(expanded))
          )
        end)
      end)

    # Ensure every included entity has :id (and foreign keys needed by Snapshot when target is loaded).
    plan =
      Map.new(plan, fn {entity, set} ->
        set = MapSet.put(set, :id)

        set =
          if entity == :window_link,
            do: MapSet.union(set, MapSet.new([:session_id, :window_id, :index])),
            else: set

        set =
          if entity == :session and MapSet.member?(set, :attached),
            do: MapSet.put(set, :attached_count),
            else: set

        {entity, ordered_fields(entity, set)}
      end)

    entities =
      Schema.entities()
      |> Enum.filter(&Map.has_key?(plan, &1))

    %{entities: entities, fields: plan}
  end

  defp wire_fields(entity) do
    entity
    |> Schema.fields()
    |> Enum.filter(fn {_name, meta} -> meta.format != nil end)
    |> Enum.map(&elem(&1, 0))
  end

  defp normalize_fields(entity, fields) do
    fields
    |> Enum.flat_map(fn
      :attached when entity == :session -> [:attached_count]
      :id when entity == :window_link -> [:session_id, :window_id, :index]
      field -> [field]
    end)
    |> Enum.uniq()
  end

  defp ordered_fields(entity, set) do
    all = Schema.fields(entity)

    set
    |> MapSet.to_list()
    |> Enum.filter(fn field ->
      meta = Map.fetch!(all, field)
      meta.format != nil
    end)
    |> Enum.sort()
  end

  defp attempt(plan, state, number) do
    state = %{state | attempts: number, rows: 0, daemon: nil, instance: nil}

    try do
      started = System.monotonic_time(:millisecond)

      {rows, state} =
        Enum.reduce(plan.entities, {%{}, state}, fn entity, {acc, state} ->
          fields = Map.fetch!(plan.fields, entity)
          {entity_rows, state} = fetch_entity(entity, fields, state, number)
          {Map.put(acc, entity, entity_rows), state}
        end)

      {instance, state} = resolve_instance(state)

      declared_fields =
        Map.new(plan.entities, fn entity ->
          base = Map.fetch!(plan.fields, entity)

          full =
            if entity == :session and :attached_count in base,
              do: [:id, :attached | base],
              else: [:id | base]

          {entity, Enum.uniq(full)}
        end)

      case Snapshot.new(rows,
             server_instance: instance,
             captured_from: started,
             captured_until: System.monotonic_time(:millisecond),
             fields: declared_fields,
             complete: plan.entities
           ) do
        {:ok, snap} ->
          if Deadline.remaining(state.deadline) == 0, do: stop(state, :timeout)
          {:ok, snap, diagnostics(state)}

        {:error, error} ->
          throw({:query_error, error, state})
      end
    catch
      {:query_error, error, state} ->
        if retryable?(error) and number < state.options.attempts and
             Deadline.remaining(state.deadline) > 0 do
          attempt(plan, state, number + 1)
        else
          final =
            if retryable?(error) do
              %Error{
                kind: :inconsistent_snapshot,
                phase: :capture,
                details: %{
                  attempts: number,
                  last_kind: error.kind,
                  commands: state.commands,
                  bytes: state.bytes
                }
              }
            else
              error
            end

          {:error, final, diagnostics(state)}
        end
    end
  end

  defp retryable?(%Error{kind: kind})
       when kind in [
              :topology_changed,
              :inconsistent_snapshot,
              :conflicting_rows,
              :conflicting_link
            ],
       do: true

  defp retryable?(%Error{kind: :command_error, details: %{code: :not_found}}), do: true
  defp retryable?(_error), do: false

  defp fetch_entity(entity, fields, state, attempt) do
    {scalars, strings} = split_fields(entity, fields)

    case list_entity(entity, scalars, strings, [], state) do
      {:ok, rows, state} ->
        {rows, state}

      {:overflow, reason, failed_state} ->
        fallback = %{attempt: attempt, entity: entity, fields: fields, reason: reason}
        state = %{failed_state | fallbacks: [fallback | failed_state.fallbacks]}
        fallback_entity(entity, scalars, strings, state)
    end
  end

  defp split_fields(entity, fields) do
    Enum.split_with(fields, fn field ->
      meta = Schema.field(entity, field)
      meta.type != :string and meta.type != {:id, :client}
    end)
  end

  defp list_entity(entity, scalars, strings, selection, state) do
    {command, arguments} = list_spec(entity)
    expr = build_format(entity, scalars, strings)

    {output, state} =
      try do
        read(state, command, arguments ++ selection ++ ["-F", expr])
      catch
        # On a 0-session server, tmux exits 1 with "no sessions" for -a listings.
        # Only treat it as empty when no earlier entity already pinned a live daemon.
        {:query_error, %Error{kind: :command_error, details: %{stderr: stderr}} = error,
         failed_state} ->
          if state.daemon == nil and entity != :session and selection == [] and is_binary(stderr) and
               (String.contains?(stderr, "no sessions") or
                  String.contains?(stderr, "no current")) do
            {"", failed_state}
          else
            throw({:query_error, error, failed_state})
          end
      end

    unless output == "" or :binary.last(output) == 10, do: stop(state, :codec_error)

    lines =
      if output == "",
        do: [],
        else: output |> binary_part(0, byte_size(output) - 1) |> :binary.split("\n", [:global])

    state = %{state | rows: state.rows + length(lines)}

    if state.rows > state.options.max_entities,
      do: stop(state, :resource_limit, %{reason: :entity_rows})

    {rows, state} =
      Enum.reduce(lines, {%{}, state}, fn line, {found, acc} ->
        {daemon, row, acc} = decode_entity_line(line, entity, scalars, strings, acc)
        acc = check_daemon(acc, daemon)
        key = row_key(entity, row)

        if Map.has_key?(found, key) and found[key] != row,
          do: stop(acc, :conflicting_rows, %{entity: entity})

        {Map.put(found, key, row), acc}
      end)

    {:ok, Map.values(rows), state}
  catch
    {:query_error,
     %Error{
       kind: :resource_limit,
       phase: :capture,
       details: %{reason: reason, cleanup: :retired}
     }, state}
    when reason in [:stdout_bytes, :total_bytes] ->
      {:overflow, reason, state}
  end

  defp fallback_entity(entity, scalars, strings, state) do
    # First fetch IDs (plus daemon identity) within the response ceiling.
    {ids, state} = list_ids(entity, state)

    if entity == :pane and length(ids) > 2 do
      split_pane_rows(Enum.sort(ids), scalars, strings, state)
    else
      individual_rows(ids, entity, scalars, strings, state)
    end
  end

  defp list_ids(entity, state) do
    {command, arguments} = list_spec(entity)

    prefix = "\#{pid}\t\#{start_time}\t"

    expr =
      case entity do
        :window_link -> prefix <> "\#{session_id}:\#{window_index}"
        :client -> prefix <> Row.format([Schema.field(:client, :id).format])
        _ -> prefix <> "\#{" <> Schema.field(entity, :id).format <> "}"
      end

    {output, state} = read(state, command, arguments ++ ["-F", expr])
    unless output == "" or :binary.last(output) == 10, do: stop(state, :codec_error)

    lines =
      if output == "",
        do: [],
        else: output |> binary_part(0, byte_size(output) - 1) |> :binary.split("\n", [:global])

    Enum.reduce(lines, {[], state}, fn line, {acc, st} ->
      {parts, st} = split_n(line, 3, entity != :client, st)
      [pid_s, start_s, id_raw] = parts
      {daemon, st} = decode_daemon(pid_s, start_s, st)
      st = check_daemon(st, daemon)

      id =
        if entity == :client do
          case Row.decode(id_raw <> "\n", 1, max_bytes: st.options.max_response_bytes) do
            {:ok, [value]} -> value
            {:error, error} -> throw({:query_error, error, st})
          end
        else
          id_raw
        end

      {[id | acc], st}
    end)
    |> then(fn {ids, st} -> {Enum.uniq(Enum.reverse(ids)), st} end)
  end

  defp split_pane_rows(ids, scalars, strings, state) when length(ids) <= 2,
    do: individual_rows(ids, :pane, scalars, strings, state)

  defp split_pane_rows(ids, scalars, strings, state) do
    {left, right} = Enum.split(ids, div(length(ids), 2))
    {left_rows, state} = pane_batch(left, scalars, strings, state)
    {right_rows, state} = pane_batch(right, scalars, strings, state)
    {dedupe_rows(:pane, left_rows ++ right_rows, state), state}
  end

  defp pane_batch([id], scalars, strings, state),
    do: individual_rows([id], :pane, scalars, strings, state)

  defp pane_batch([first | _] = ids, scalars, strings, state) do
    last = List.last(ids)
    filter = ~S"#{&&:#{>=:#{pane_id}," <> first <> ~S"},#{<=:#{pane_id}," <> last <> "}}"

    case list_entity(:pane, scalars, strings, ["-f", filter], state) do
      {:ok, rows, state} ->
        unless MapSet.new(rows, & &1.id) == MapSet.new(ids), do: stop(state, :topology_changed)
        {rows, state}

      {:overflow, _reason, state} ->
        split_pane_rows(ids, scalars, strings, state)
    end
  end

  defp individual_rows(ids, entity, scalars, strings, state) do
    expr = build_format(entity, scalars, strings)
    target_flag = if entity == :client, do: "-c", else: "-t"

    {rows, state} =
      Enum.map_reduce(ids, state, fn id, acc ->
        {output, acc} = read(acc, "display-message", ["-p", target_flag, id, expr])
        unless :binary.last(output) == 10, do: stop(acc, :codec_error)
        line = binary_part(output, 0, byte_size(output) - 1)
        {daemon, row, acc} = decode_entity_line(line, entity, scalars, strings, acc)
        acc = check_daemon(acc, daemon)

        unless row_target_id(entity, row) == id,
          do: stop(acc, :topology_changed, %{entity: entity})

        {row, acc}
      end)

    {dedupe_rows(entity, rows, state), state}
  end

  defp row_target_id(:window_link, row), do: "#{row.session_id}:#{row.index}"
  defp row_target_id(_entity, row), do: row.id

  defp dedupe_rows(entity, rows, state) do
    rows
    |> Enum.reduce(%{}, fn row, found ->
      key = row_key(entity, row)

      if Map.has_key?(found, key) and found[key] != row,
        do: stop(state, :conflicting_rows, %{entity: entity})

      Map.put(found, key, row)
    end)
    |> Map.values()
  end

  defp list_spec(:session), do: {"list-sessions", []}
  defp list_spec(:window), do: {"list-windows", ["-a"]}
  defp list_spec(:window_link), do: {"list-windows", ["-a"]}
  defp list_spec(:pane), do: {"list-panes", ["-a"]}
  defp list_spec(:client), do: {"list-clients", []}

  defp build_format(entity, scalars, strings) do
    scalar_part =
      ["pid", "start_time" | Enum.map(scalars, &Schema.field(entity, &1).format)]
      |> Enum.map_join("\t", &(~S"#{" <> &1 <> "}"))

    case strings do
      [] ->
        scalar_part

      _ ->
        string_part = Row.format(Enum.map(strings, &Schema.field(entity, &1).format))
        scalar_part <> "\t" <> string_part
    end
  end

  defp decode_entity_line(line, entity, scalars, strings, state) do
    scalar_count = 2 + length(scalars)
    expected_parts = if strings == [], do: scalar_count, else: scalar_count + 1
    {parts, state} = split_n(line, expected_parts, strings == [], state)

    {scalar_values, string_tail} =
      if strings == [], do: {parts, nil}, else: Enum.split(parts, scalar_count)

    [pid_s, start_s | field_values] = scalar_values
    {daemon, state} = decode_daemon(pid_s, start_s, state)

    row =
      Enum.zip(scalars, field_values)
      |> Map.new(fn {field, value} ->
        meta = Schema.field(entity, field)
        {field, decode_field(state, value <> "\n", meta, entity, field, :escaped_v1)}
      end)

    row =
      case strings do
        [] ->
          row

        _ ->
          [encoded] = string_tail

          case Row.decode(encoded <> "\n", length(strings),
                 max_bytes: state.options.max_response_bytes
               ) do
            {:ok, values} ->
              Enum.zip(strings, values)
              |> Enum.reduce(row, fn {field, value}, acc ->
                meta = Schema.field(entity, field)
                Map.put(acc, field, decode_field(state, value <> "\n", meta, entity, field, :raw))
              end)

            {:error, error} ->
              path =
                case error.path do
                  [index] -> [entity, Enum.at(strings, index)]
                  _ -> [entity]
                end

              throw({:query_error, %{error | path: path}, state})
          end
      end

    {daemon, row, state}
  end

  defp split_n(line, count, exact?, state) do
    parts = :binary.split(line, "\t", [:global])

    cond do
      length(parts) < count ->
        stop(state, :codec_error, %{reason: :row_fields})

      length(parts) == count ->
        {parts, state}

      exact? ->
        stop(state, :codec_error, %{reason: :row_fields})

      true ->
        {head, tail} = Enum.split(parts, count - 1)
        {head ++ [Enum.join(tail, "\t")], state}
    end
  end

  defp decode_daemon(pid_s, start_s, state) do
    with {:ok, pid} <- Codec.decode_field(pid_s <> "\n", :integer, min: 1, max: 2_147_483_647),
         {:ok, started} <- Codec.decode_field(start_s <> "\n", :integer, min: 1) do
      {{pid, started}, state}
    else
      {:error, error} -> throw({:query_error, error, state})
    end
  end

  defp check_daemon(%{daemon: nil} = state, {pid, _started} = daemon) do
    case ProcessIdentity.read(pid) do
      {:ok, instance} -> %{state | daemon: daemon, instance: instance}
      {:error, _error} -> stop(state, :identity_unavailable)
    end
  end

  defp check_daemon(%{daemon: daemon} = state, daemon), do: state
  defp check_daemon(state, _other), do: stop(state, :topology_changed, %{reason: :daemon_changed})

  defp resolve_instance(%{daemon: {pid, _started}, instance: before_instance} = state) do
    case ProcessIdentity.read(pid) do
      {:ok, ^before_instance} -> {before_instance, state}
      {:ok, _other} -> stop(state, :topology_changed, %{reason: :daemon_changed})
      {:error, _error} -> stop(state, :identity_unavailable)
    end
  end

  defp resolve_instance(%{daemon: nil} = state) do
    {output, state} = read_command(state, Probe.command(~S"#{pid}"))

    case Codec.decode_field(output, :integer, min: 1, max: 2_147_483_647) do
      {:ok, pid} ->
        case ProcessIdentity.read(pid) do
          {:ok, instance} -> {instance, state}
          {:error, _error} -> stop(state, :identity_unavailable)
        end

      {:error, error} ->
        throw({:query_error, error, state})
    end
  end

  defp decode_field(state, output, metadata, entity, field, encoding) do
    {type, options} =
      case metadata.type do
        {:id, :client} -> {:string, [encoding: encoding]}
        {:id, _} -> {:string, []}
        :string -> {:string, [encoding: encoding]}
        :nullable_integer -> {:integer, [min: 0, max: 2_147_483_647]}
        :integer -> {:integer, [min: 0, max: 2_147_483_647]}
        :boolean -> {:boolean, []}
      end

    result =
      if metadata.nullable and output == "\n",
        do: {:ok, nil},
        else:
          Codec.decode_field(
            output,
            type,
            Keyword.put(options, :max_bytes, state.options.max_response_bytes)
          )

    case result do
      {:ok, value} ->
        unless Schema.valid_value?(metadata, value),
          do: stop(state, :invalid_field, %{entity: entity, field: field})

        value

      {:error, error} ->
        throw({:query_error, %{error | path: [entity, field]}, state})
    end
  end

  defp row_key(:window_link, row), do: {row.session_id, row.index, row.window_id}
  defp row_key(_entity, row), do: row.id

  defp response_limit(state),
    do: min(state.options.max_bytes - state.bytes, state.options.max_response_bytes)

  defp read(state, command, arguments),
    do: read_command(state, Command.new(command, arguments))

  defp read_command(state, command) do
    if state.commands >= state.options.max_commands,
      do: stop(state, :resource_limit, %{reason: :commands})

    limit = response_limit(state)
    if limit <= 0, do: stop(state, :resource_limit, %{reason: :bytes})
    state = %{state | commands: state.commands + 1}

    result =
      Server.run(state.server, command,
        deadline: state.deadline,
        max_stdout_bytes: limit,
        max_stderr_bytes: min(limit, 65_536),
        max_total_bytes: limit
      )

    data =
      case result do
        {:ok, data} -> data
        {:error, error} -> error.details
      end

    bytes = byte_size(Map.get(data, :stdout, "")) + byte_size(Map.get(data, :stderr, ""))
    state = %{state | bytes: state.bytes + bytes}

    if state.bytes > state.options.max_bytes, do: stop(state, :resource_limit, %{reason: :bytes})

    case result do
      {:ok, output} -> {output.stdout, state}
      {:error, error} -> throw({:query_error, error, state})
    end
  end

  defp diagnostics(state) do
    %{
      commands: state.commands,
      bytes: state.bytes,
      attempts: state.attempts,
      fallbacks: Enum.reverse(state.fallbacks)
    }
  end

  defp stop(state, kind, details \\ %{}) do
    throw(
      {:query_error,
       %Error{
         kind: kind,
         phase: :capture,
         details: Map.merge(%{commands: state.commands, bytes: state.bytes}, details)
       }, state}
    )
  end
end
