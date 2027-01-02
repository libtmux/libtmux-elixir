defmodule LibTmux.Action do
  @moduledoc """
  Shared helpers and result contracts for pane, window and session actions.

  Pass a `LibTmux.Server` for one-shot commands or a `LibTmux.Control` for a
  persistent connection. Ordinary actions return `{:ok, result}` / `:ok` for
  completed commands and raise `LibTmux.Action.CompletionError` or
  `LibTmux.Error` from bang (`!`) functions.

  ## Examples

  ```elixir
  alias LibTmux.{Pane, Server, Snapshot, Window}

  Server.with_owned(fn server ->
    Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
    [window] = server |> Server.snapshot!() |> Snapshot.windows() |> Enum.to_list()
    :ok = Window.rename!(server, window, "editor")
    [pane] = server |> Server.snapshot!() |> Snapshot.panes() |> Enum.to_list()
    :ok = Pane.send_text!(server, pane, "hello")
  end)
  ```

  ## Guarantees and limits

  - No action changes transport, replays a mutation or refreshes an
    observation. Targeted one-shot actions check the server incarnation with
    an unaliased native `list-commands` read; the check leaves a check/use
    race and applicable hooks still run.
  - Failed, skipped and unknown outcomes return
    `{:error, %LibTmux.Action.CompletionError{result: original_result}}`.
    `value` holds the completed command's value; `details` retains bounded
    evidence. Acknowledgement does not prove that a program processed input or
    finished running.
  - API errors use `LibTmux.Error`; admitted control errors preserve the
    recovery handle in `LibTmux.Control.ExecutionError`. Lower-level
    `LibTmux.Control` and `LibTmux.Operation` bang functions retain canonical
    outcomes as values.
  - Action errors with kind `:invalid_command` include a validation `path` such
    as `[:options, :size]` and a bounded `details.reason` describing accepted
    inputs; rejected values are not retained. Targeted one-shot actions
    validate both native process specifications before the identity read.
    Session creation has no observed target; it validates its command and runs
    without an identity
  read. Native byte/count refusals use paths such as `[:process, :argv]` or
  `[:process, :frame]`.
  Preparation does not check filesystem existence or guarantee execution.

  A nonzero one-shot client exit reports `:failed` with `:observed` certainty:
  its exit status is observed, not an authenticated tmux command reply or
  proof that no effects occurred.

  Kill actions run one-shot only: a Control connection returns
  `unsupported_transport` before any I/O, because it cannot kill what it is
  attached to. A kill command prints nothing, so a completed result has the
  value `:ok`.

  Optional session context checks physical membership at tmux's command
  resolution. It does not bind a particular WindowLink index when a window
  has multiple links in that session. `LibTmux.WindowLink.unlink/3` acts on one
  captured binding.
  See `LibTmux.Pane.split/3`, `LibTmux.Pane.send_text/4` and
  `LibTmux.Window.rename/4` for caller examples.
  """
  alias LibTmux.{Codec, Command, Control, Deadline, Error, Format, ProcessIdentity, Ref, Server}
  alias LibTmux.Control.Request
  alias LibTmux.Server.Probe
  alias LibTmux.Transport.Native

  @typedoc "Explicitly selected one-shot descriptor or pinned qualified connection."
  @type connection :: Server.t() | Control.t()
  @typedoc "A 1..600000ms execution budget, default 5000ms; optional exact session ref or observation for physical targets."
  @type option :: {:timeout, 1..600_000} | {:session, Ref.t() | LibTmux.Session.t()}
  @typedoc "One deadline for an exact window membership action."
  @type membership_option :: {:timeout, 1..600_000}
  @typedoc "Absolute cell dimensions for a pane or window resize. Supply a width, a height or both."
  @type resize_option :: option() | {:width | :height, 1..10_000 | nil}
  @typedoc "Detached creation on an existing server; default command/shell and directory unless supplied."
  @type creation_option ::
          {:timeout, 1..600_000}
          | {:cwd, binary()}
          | {:command, :default | {:shell, binary()} | {:argv, nonempty_list(binary())}}
  @typedoc "A created native ID and its verified bound reference, or `nil` when incarnation could not be confirmed."
  @type creation_value :: %{id: String.t(), ref: Ref.t() | nil}
  @typedoc """
  A completed action's value and original transport evidence.

  Only completed results appear in an action's `{:ok, result}` tuple. Command
  acknowledgement remains distinct from external program completion.

  A completed split carries `t:LibTmux.Pane.split_value/0`. See
  `LibTmux.Pane.split/3` for its identity and lifetime limits.
  """
  @type result(value) ::
          %{
            outcome: :completed,
            certainty: Error.certainty(),
            evidence: atom(),
            transport: :one_shot | :control,
            value: value,
            details: map()
          }
  @typedoc "A failed, skipped or unknown action outcome retained inside CompletionError."
  @type unsuccessful_result :: %{
          outcome: :failed | :skipped | :unknown,
          certainty: Error.certainty(),
          evidence: atom(),
          transport: :one_shot | :control,
          value: nil,
          details: map()
        }
  @typedoc "An API refusal, unsuccessful outcome or managed execution error retaining recovery context."
  @type error ::
          Error.t() | LibTmux.Action.CompletionError.t() | LibTmux.Control.ExecutionError.t()

  @keys ~w(Enter Space Tab BTab BSpace Escape Up Down Left Right Home End PageUp PageDown Insert Delete)
  @modified_keys ~w(Up Down Left Right Home End PageUp PageDown Insert Delete)
  @ungrouped_session ~S"#{!=:#{session_grouped},1}"
  @grouped_reply "libtmux: grouped session"
  @stale_link_reply "libtmux: stale window link"
  @wait_channel ~r/\A[A-Za-z0-9_.:@][A-Za-z0-9_.:@-]{0,127}\z/
  @layout_presets %{
    even_horizontal: "even-horizontal",
    even_vertical: "even-vertical",
    main_horizontal: "main-horizontal",
    main_vertical: "main-vertical",
    tiled: "tiled"
  }
  @control_admitted [
    :new_session,
    :new_window,
    :split,
    :rename_session,
    :rename_window,
    :resize_pane,
    :resize_window,
    :send_text,
    :send_keys,
    :select_window,
    :select_layout,
    :move_window,
    :select_pane,
    :swap_pane
  ]
  @one_shot_only [
    :capture,
    :wait_for_text,
    :link_window,
    :unlink_window,
    :kill_server,
    :kill_session,
    :kill_window,
    :kill_pane,
    :swap_window,
    :rotate_window,
    :respawn_pane,
    :clear_history,
    :wait_for
  ]

  @doc false
  def control_admitted_actions, do: @control_admitted

  @doc false
  def one_shot_only_actions, do: @one_shot_only

  @doc false
  def run(kind, %Control{}, _target, _value, _options) when kind in @one_shot_only,
    do: failure(:unsupported_transport)

  def run(:new_session, %Control{} = control, nil, name, options) do
    entered_at = System.monotonic_time(:millisecond)

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, _command} <-
           command(
             :new_session,
             nil,
             name,
             options,
             nil,
             :control,
             Control.native_helper(control)
           ),
         request = Request.action(:new_session, nil, name, options),
         {:ok, result} <- Control.execute_deadline(control, request, deadline) do
      {:ok, result(result, :control, action_value(:new_session, result))}
      |> created_control_session(control)
      |> require_completion()
    end
  end

  def run(:kill_server, %Server{} = server, nil, nil, options) do
    entered_at = System.monotonic_time(:millisecond)

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, command} <- command(:kill_server, nil, nil, options, nil, :one_shot),
         {:ok, _payload} <- Server.prepare_command(server, command) do
      server
      |> execute(:kill_server, command, deadline)
      |> require_completion()
    end
  end

  def run(:wait_for, %Server{} = server, nil, channel, options) do
    entered_at = System.monotonic_time(:millisecond)

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, command} <- command(:wait_for, nil, channel, options, nil, :one_shot),
         {:ok, _payload} <- Server.prepare_command(server, command) do
      server
      |> execute(:wait_for, command, deadline)
      |> require_completion()
    end
  end

  def run(:new_session, %Server{} = server, nil, name, options) do
    entered_at = System.monotonic_time(:millisecond)

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, command} <-
           command(:new_session, nil, name, options, nil, :one_shot, Server.native_helper(server)),
         {:ok, _payload} <- Server.prepare_command(server, command) do
      execute(server, :new_session, command, deadline)
      |> bind_created_session(server, deadline)
      |> require_completion()
    end
  end

  def run(kind, connection, target, value, options) do
    with {:ok, ref} <- Ref.coerce(target) do
      run_ref(kind, connection, ref, value, options)
    end
  end

  defp run_ref(kind, connection, %Ref{} = target, value, options) do
    entered_at = System.monotonic_time(:millisecond)

    {lane, helper} =
      case connection do
        %Control{} -> {:control, Control.native_helper(connection)}
        %Server{} = server -> {:one_shot, Server.native_helper(server)}
      end

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, value} <- coerce_value(kind, value),
         {:ok, options} <- coerce_session_option(options),
         {:ok, command} <-
           command(kind, target, value, options, target.server_instance, lane, helper) do
      case connection do
        %Control{} ->
          request = Request.action(kind, target, value, options)

          with {:ok, result} <- Control.execute_deadline(connection, request, deadline),
               do: {:ok, result(result, :control, action_value(kind, result))}

        %Server{} ->
          with :ok <- prepare_targeted(connection, command, options[:verify]) do
            execute_targeted(connection, kind, target, command, options, deadline)
          end
      end
      |> created_value(kind, target)
      |> require_completion()
    end
  end

  defp coerce_value(:link_window, {destination, index}) do
    with {:ok, ref} <- Ref.coerce(destination), do: {:ok, {ref, index}}
  end

  defp coerce_value(:move_window, {destination, index}) do
    with {:ok, ref} <- Ref.coerce(destination), do: {:ok, {ref, index}}
  end

  defp coerce_value(kind, destination) when kind in [:swap_window, :swap_pane] do
    Ref.coerce(destination)
  end

  defp coerce_value(_kind, value), do: {:ok, value}

  defp coerce_session_option(options) do
    case Keyword.fetch(options, :session) do
      {:ok, nil} ->
        {:ok, options}

      {:ok, session} ->
        case Ref.coerce(session) do
          {:ok, ref} -> {:ok, Keyword.put(options, :session, ref)}
          error -> error
        end

      :error ->
        {:ok, options}
    end
  end

  @doc false
  def wait_for_text(%Control{}, _target, _text, _options), do: failure(:unsupported_transport)

  def wait_for_text(%Server{} = server, target, text, options) do
    with {:ok, ref} <- Ref.coerce(target) do
      wait_for_text_ref(server, ref, text, options)
    end
  end

  def wait_for_text(_connection, _target, _text, _options), do: failure(:invalid_target)

  defp wait_for_text_ref(%Server{} = server, %Ref{} = target, text, options) do
    entered_at = System.monotonic_time(:millisecond)

    with {:ok, deadline, options} <- prepare_options(options, entered_at),
         {:ok, options} <- coerce_session_option(options),
         {:ok, match, interval, capture_options} <- text_wait_options(text, options),
         {:ok, command} <-
           command(:capture, target, nil, capture_options, target.server_instance, :one_shot),
         :ok <- prepare_targeted(server, command, capture_options[:verify]) do
      wait = %{
        server: server,
        target: target,
        text: text,
        match: match,
        interval: interval,
        capture_options: capture_options,
        command: command,
        deadline: deadline,
        entered_at: entered_at
      }

      wait_for_screen(wait, nil, 0)
    end
  end

  defp text_wait_options(text, options) do
    {match, options} = Keyword.pop(options, :match, :substring)
    {interval, options} = Keyword.pop(options, :interval, 100)

    unless match in [:substring, :line],
      do: invalid!([:options, :match], "expected :substring or :line")

    unless is_binary(text) and byte_size(text) in 1..1_048_576,
      do: invalid!([:text], "expected 1..1048576 bytes")

    if match == :line and :binary.match(text, "\n") != :nomatch,
      do: invalid!([:text], "expected one line without a newline")

    unless is_integer(interval) and interval in 1..600_000,
      do: invalid!([:options, :interval], "expected an integer interval in 1..600000ms")

    {:ok, match, interval, options}
  rescue
    error in Error -> {:error, error}
  end

  defp wait_for_screen(wait, last_screen, attempts) do
    if Deadline.remaining(wait.deadline) == 0 do
      {:error,
       %Error{
         kind: :timeout,
         phase: :wait_for_text,
         certainty: if(attempts == 0, do: :no_write, else: :observed),
         path: [:pane, wait.target.id],
         details: text_wait_details(wait, last_screen, attempts)
       }}
    else
      poll_screen(wait, last_screen, attempts + 1)
    end
  end

  defp poll_screen(wait, last_screen, attempts) do
    result =
      execute_targeted(
        wait.server,
        :capture,
        wait.target,
        wait.command,
        wait.capture_options,
        wait.deadline
      )
      |> require_completion()

    case result do
      {:ok, %{value: screen}} ->
        if text_matches?(screen, wait.text, wait.match) and Deadline.remaining(wait.deadline) > 0 do
          result
        else
          Process.sleep(min(wait.interval, Deadline.remaining(wait.deadline)))
          wait_for_screen(wait, screen, attempts)
        end

      {:error, %Error{kind: :timeout} = error} ->
        details =
          Map.put(error.details, :text_wait, text_wait_details(wait, last_screen, attempts))

        {:error, %{error | details: details}}

      {:error, _error} ->
        result
    end
  end

  defp text_matches?(screen, text, :substring), do: :binary.match(screen, text) != :nomatch
  defp text_matches?(screen, text, :line), do: text in :binary.split(screen, "\n", [:global])

  defp text_wait_details(wait, last_screen, attempts) do
    %{
      expected: wait.text,
      match: wait.match,
      attempts: attempts,
      elapsed_ms: System.monotonic_time(:millisecond) - wait.entered_at,
      last_screen: last_screen
    }
  end

  @doc false
  def unwrap({:ok, %{outcome: :completed, value: value}}), do: value
  def unwrap({:error, error}), do: raise(error)

  defp require_completion({:ok, %{outcome: :completed}} = result), do: result

  defp require_completion({:ok, %{outcome: outcome} = result})
       when outcome in [:failed, :skipped, :unknown],
       do: {:error, %LibTmux.Action.CompletionError{result: result}}

  defp require_completion({:error, _error} = error), do: error

  defp prepare_options(options, entered_at) do
    options = options!(options)
    {timeout, options} = Keyword.pop(options, :timeout, 5000)

    unless is_integer(timeout) and timeout in 1..600_000,
      do: invalid!([:options, :timeout], "expected an integer timeout in 1..600000ms")

    {:ok, Deadline.new(timeout, now: entered_at), options}
  rescue
    error in Error -> {:error, error}
  end

  @doc false
  def command(kind, target, value, options, instance, lane, helper \\ nil) do
    options = options |> options!(defaults(kind)) |> Keyword.put(:native_helper, helper)

    with :ok <- target(kind, target, instance),
         :ok <- session(options[:session], instance),
         :ok <- lane(kind, value, lane),
         :ok <- target_lane(kind, target, lane) do
      command = build(kind, target, value, options, lane)
      if lane == :one_shot, do: validate_argv!(command)
      {:ok, command}
    end
  rescue
    error in Error -> {:error, error}
  end

  @doc false
  # `proof` is a tmux format that is 1 for the new pane and for no other.
  def split_with_process(%Ref{} = target, proof, options),
    do:
      command(:split, target, {:with_process, proof}, options, target.server_instance, :one_shot)

  @doc false
  def decode_split_process(output, instance) do
    with [id, pid, "1\n"] <- :binary.split(output, ":", [:global]),
         {:ok, pane} <- Ref.new(:pane, id, instance),
         {:ok, pid} <- Codec.decode_field(pid <> "\n", :integer, min: 1, max: 2_147_483_647) do
      {:ok, pane, pid}
    else
      _ -> invalid_reply()
    end
  end

  defp options!(options, defaults \\ nil) do
    unless Keyword.keyword?(options), do: invalid!([:options], "expected a keyword list")

    Enum.reduce(options, MapSet.new(), fn {key, _value}, seen ->
      if MapSet.member?(seen, key), do: invalid!([:options, key], "expected each option once")

      if defaults != nil and not Keyword.has_key?(defaults, key),
        do: invalid!([:options, key], "unknown option for this action")

      MapSet.put(seen, key)
    end)

    if defaults, do: Keyword.validate!(options, defaults), else: options
  end

  defp defaults(:split),
    do: [
      session: nil,
      axis: :vertical,
      size: nil,
      before: false,
      detached: true,
      cwd: nil,
      command: :default
    ]

  defp defaults(:capture),
    do: [
      session: nil,
      start_line: 0,
      end_line: :last,
      join_lines: false,
      max_bytes: 65_536,
      verify: :preflight
    ]

  defp defaults(kind) when kind in [:resize_pane, :resize_window],
    do: [session: nil, width: nil, height: nil]

  defp defaults(kind) when kind in [:rename_session, :kill_server, :kill_session], do: []

  defp defaults(kind) when kind in [:link_window, :unlink_window], do: []

  defp defaults(:wait_for), do: [mode: :wait]
  defp defaults(:move_window), do: [detached: true, kill_existing: false]
  defp defaults(kind) when kind in [:swap_window, :swap_pane], do: [detached: true]
  defp defaults(:rotate_window), do: [session: nil, direction: :down]

  defp defaults(:respawn_pane),
    do: [session: nil, kill_running: false, cwd: nil, command: :default]

  defp defaults(kind) when kind in [:new_session, :new_window],
    do: [cwd: nil, command: :default]

  defp defaults(kind)
       when kind in [
              :rename_window,
              :send_text,
              :send_keys,
              :kill_window,
              :kill_pane,
              :select_window,
              :select_layout,
              :select_pane,
              :clear_history
            ],
       do: [session: nil]

  defp defaults(_kind), do: invalid!([:action], "expected a supported domain action")

  defp target(kind, nil, _instance) when kind in [:new_session, :kill_server, :wait_for], do: :ok

  defp target(kind, _target, _instance) when kind in [:new_session, :kill_server, :wait_for],
    do: failure(:invalid_target)

  defp target(:move_window, %Ref{entity: entity} = target, instance)
       when entity in [:window, :window_link],
       do: Ref.validate(target, instance)

  defp target(kind, %Ref{entity: entity} = target, instance) do
    expected =
      case kind do
        kind when kind in [:rename_session, :new_window, :kill_session] ->
          :session

        kind
        when kind in [
               :rename_window,
               :resize_window,
               :link_window,
               :kill_window,
               :select_window,
               :select_layout,
               :swap_window,
               :rotate_window
             ] ->
          :window

        kind
        when kind in [
               :split,
               :resize_pane,
               :send_text,
               :send_keys,
               :capture,
               :kill_pane,
               :select_pane,
               :swap_pane,
               :respawn_pane,
               :clear_history
             ] ->
          :pane

        :unlink_window ->
          :window_link
      end

    if expected == entity, do: Ref.validate(target, instance), else: failure(:invalid_target)
  end

  defp target(_kind, _target, _instance), do: failure(:invalid_target)

  defp session(nil, _instance), do: :ok
  defp session(%Ref{entity: :session} = session, instance), do: Ref.validate(session, instance)
  defp session(_session, _instance), do: failure(:invalid_target)

  defp lane(kind, _value, :control) when kind in @one_shot_only,
    do: failure(:unsupported_transport)

  defp lane(_kind, _value, _lane), do: :ok

  defp target_lane(:move_window, %Ref{entity: :window_link}, :control),
    do: failure(:unsupported_transport)

  defp target_lane(_kind, _target, _lane), do: :ok

  defp target_string(%Ref{entity: :session, id: id}, nil), do: id
  defp target_string(%Ref{entity: :pane, id: id}, %Ref{id: session}), do: session <> ":." <> id
  defp target_string(%Ref{entity: :window, id: id}, %Ref{id: session}), do: session <> ":" <> id
  defp target_string(%Ref{id: id}, nil), do: id

  defp build(kind, target, value, options, _lane)
       when kind not in [:split, :new_session, :new_window, :move_window],
       do: build(kind, target, value, options)

  defp build(
         :move_window,
         %Ref{entity: :window_link, id: {session_id, idx, window_id}} = source,
         {%Ref{entity: :session} = destination, index},
         options,
         :one_shot
       ) do
    case Ref.validate(destination, source.server_instance) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    source_target = session_id <> ":" <> window_index!(idx)
    dest_session = destination.id <> ":"
    dest_target = dest_session <> window_index!(index)

    args =
      flag(options[:detached], "-d", :detached) ++
        flag(options[:kill_existing], "-k", :kill_existing) ++
        ["-s", source_target, "-t", dest_target]

    move = new_command!("move-window", args)

    binding =
      ~S"#{==:#{session_id}:#{window_index}:#{window_id}," <>
        source_target <> ":" <> window_id <> "}"

    grouped = Server.probe_command({:literal, @grouped_reply})
    stale = Server.probe_command({:literal, @stale_link_reply})

    dest_checked = guarded_membership(dest_session, @ungrouped_session, move, grouped)
    src_checked = guarded_membership(source_target, @ungrouped_session, dest_checked, grouped)
    guarded_membership(source_target, binding, src_checked, stale)
  end

  defp build(:move_window, source, destination, options, _lane),
    do: build(:move_window, source, destination, options)

  defp build(kind, target, name, options, lane) when kind in [:new_session, :new_window] do
    name = name!(name)

    unless options[:command] == :default or match?({:shell, _}, options[:command]) or
             match?({:argv, _}, options[:command]),
           do:
             invalid!(
               [:options, :command],
               "creation expects :default, {:shell, bytes} or {:argv, arguments}"
             )

    {command, args, field} =
      case kind do
        :new_session -> {"new-session", ["-s", name], "session_id"}
        :new_window -> {"new-window", ["-t", target.id <> ":", "-n", name], "window_id"}
      end

    format =
      if lane == :control,
        do: "\#{" <> field <> "}",
        else: "\#{" <> field <> "}\t\#{pid}\t\#{start_time}"

    new_command!(
      command,
      ["-d", "-P", "-F", format | args] ++
        cwd_args(options[:cwd]) ++
        ["--" | pane_command!(options[:command], options[:native_helper])]
    )
  end

  defp build(:split, target, evidence, options, lane) do
    axis =
      case options[:axis] do
        :horizontal -> "-h"
        :vertical -> "-v"
        _ -> invalid!([:options, :axis], "expected :horizontal or :vertical")
      end

    size =
      case options[:size] do
        nil -> []
        {:percent, n} when is_integer(n) and n in 1..99 -> ["-l", "#{n}%"]
        {:cells, n} when is_integer(n) and n in 1..32_767 -> ["-l", Integer.to_string(n)]
        _ -> invalid!([:options, :size], "expected nil, {:cells, 1..32767} or {:percent, 1..99}")
      end

    argv = pane_command!(options[:command], options[:native_helper])

    format =
      case {evidence, lane} do
        {{:with_process, proof}, _} -> ~S"#{pane_id}:#{pane_pid}:" <> proof
        {_, :control} -> ~S"#{pane_id}"
        _ -> ~S"#{pane_id}" <> "\t" <> ~S"#{pid}" <> "\t" <> ~S"#{start_time}"
      end

    args =
      ["-t", target_string(target, options[:session]), "-P", "-F", format, axis] ++
        flag(options[:detached], "-d", :detached) ++
        flag(options[:before], "-b", :before) ++ size ++ cwd_args(options[:cwd]) ++ ["--" | argv]

    new_command!("split-window", args)
  end

  defp build(kind, target, name, options) when kind in [:rename_session, :rename_window] do
    command = if kind == :rename_session, do: "rename-session", else: "rename-window"

    new_command!(command, [
      "-t",
      target_string(target, options[:session]),
      "--",
      name!(name)
    ])
  end

  defp build(:kill_server, nil, nil, _options), do: new_command!("kill-server", [])

  defp build(:wait_for, nil, channel, options),
    do: wait_for_command!(channel, options[:mode])

  defp build(:select_window, target, nil, options),
    do: new_command!("select-window", ["-t", target_string(target, options[:session])])

  defp build(:select_layout, target, layout, options) do
    name = layout!(layout)
    new_command!("select-layout", ["-t", target_string(target, options[:session]), "--", name])
  end

  defp build(:move_window, source, {%Ref{entity: :session} = destination, index}, options) do
    case Ref.validate(destination, source.server_instance) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    source_target =
      case source do
        %Ref{entity: :window, id: id} -> id
        %Ref{entity: :window_link, id: {session_id, idx, _window_id}} -> "#{session_id}:#{idx}"
      end

    target = destination.id <> ":" <> window_index!(index)

    args =
      flag(options[:detached], "-d", :detached) ++
        flag(options[:kill_existing], "-k", :kill_existing) ++ ["-s", source_target, "-t", target]

    new_command!("move-window", args)
  end

  defp build(:move_window, _source, _destination, _options),
    do: invalid!([:destination], "expected an exact session reference or observation")

  defp build(:swap_window, source, %Ref{entity: :window} = destination, options) do
    case Ref.validate(destination, source.server_instance) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    args = flag(options[:detached], "-d", :detached) ++ ["-s", source.id, "-t", destination.id]
    new_command!("swap-window", args)
  end

  defp build(:swap_window, _source, _destination, _options),
    do: invalid!([:destination], "expected an exact window reference or observation")

  defp build(:rotate_window, target, nil, options) do
    direction =
      case options[:direction] do
        :down -> ["-D"]
        :up -> ["-U"]
        _ -> invalid!([:options, :direction], "expected :down or :up")
      end

    new_command!("rotate-window", direction ++ ["-t", target_string(target, options[:session])])
  end

  defp build(:select_pane, target, nil, options),
    do: new_command!("select-pane", ["-t", target_string(target, options[:session])])

  defp build(:swap_pane, source, %Ref{entity: :pane} = destination, options) do
    case Ref.validate(destination, source.server_instance) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    args = flag(options[:detached], "-d", :detached) ++ ["-s", source.id, "-t", destination.id]
    new_command!("swap-pane", args)
  end

  defp build(:swap_pane, _source, _destination, _options),
    do: invalid!([:destination], "expected an exact pane reference or observation")

  defp build(:respawn_pane, target, nil, options) do
    unless options[:command] == :default or match?({:shell, _}, options[:command]) or
             match?({:argv, _}, options[:command]),
           do:
             invalid!(
               [:options, :command],
               "respawn expects :default, {:shell, bytes} or {:argv, arguments}"
             )

    args =
      flag(options[:kill_running], "-k", :kill_running) ++
        cwd_args(options[:cwd]) ++
        ["-t", target_string(target, options[:session]), "--"] ++
        pane_command!(options[:command], options[:native_helper])

    new_command!("respawn-pane", args)
  end

  defp build(:clear_history, target, nil, options),
    do: new_command!("clear-history", ["-t", target_string(target, options[:session])])

  defp build(kind, target, nil, options)
       when kind in [:kill_session, :kill_window, :kill_pane] do
    command = kind |> Atom.to_string() |> String.replace("_", "-")
    new_command!(command, ["-t", target_string(target, options[:session])])
  end

  defp build(:send_text, target, bytes, options) do
    # tmux 3.8 permits 1000 command argv entries: five fixed plus the input bytes.
    unless is_binary(bytes) and byte_size(bytes) <= 995,
      do: invalid!([:text], "expected at most 995 bytes")

    # Hex keys preserve individual bytes, including NUL and invalid UTF-8.
    encoded = for <<byte <- bytes>>, do: Integer.to_string(byte, 16)
    args = ["-H", "-t", target_string(target, options[:session]), "--" | encoded]
    # Empty key lists would resend tmux's triggering key rather than send nothing.
    new_command!("send-keys", if(encoded == [], do: args ++ [""], else: args))
  end

  defp build(:send_keys, target, keys, options) do
    unless keys != [] and bounded_list?(keys, 128),
      do: invalid!([:keys], "expected a list of 1..128 supported key names")

    Enum.each(Enum.with_index(keys), fn {key, index} ->
      unless key?(key), do: invalid!([:keys, index], "expected a supported tmux key name")
    end)

    new_command!("send-keys", ["-t", target_string(target, options[:session]), "--" | keys])
  end

  defp build(:capture, target, _value, options) do
    unless options[:verify] in [:preflight, :same_client],
      do: invalid!([:options, :verify], "expected :preflight or :same_client")

    unless is_integer(options[:max_bytes]) and options[:max_bytes] in 0..1_048_576,
      do: invalid!([:options, :max_bytes], "expected an integer in 0..1048576")

    unless is_integer(options[:start_line]) and options[:start_line] in -32_768..32_767,
      do: invalid!([:options, :start_line], "expected an integer in -32768..32767")

    args =
      [
        "-p",
        "-t",
        target_string(target, options[:session]),
        "-S",
        line(options[:start_line]),
        "-E",
        line(options[:end_line])
      ] ++ flag(options[:join_lines], "-J", :join_lines)

    new_command!("capture-pane", args)
  end

  defp build(kind, target, _value, options) when kind in [:resize_pane, :resize_window] do
    dimensions =
      Enum.flat_map([width: "-x", height: "-y"], fn {field, flag} ->
        case options[field] do
          nil -> []
          size when is_integer(size) and size in 1..10_000 -> [flag, Integer.to_string(size)]
          _ -> invalid!([:options, field], "expected an integer size in 1..10000 cells")
        end
      end)

    if dimensions == [], do: invalid!([:options], "expected a width, a height or both")

    command = if kind == :resize_pane, do: "resize-pane", else: "resize-window"
    new_command!(command, ["-t", target_string(target, options[:session]) | dimensions])
  end

  defp build(:link_window, source, {%Ref{entity: :session} = destination, index}, _options) do
    case Ref.validate(destination, source.server_instance) do
      :ok -> :ok
      {:error, error} -> raise error
    end

    session = destination.id <> ":"
    target = session <> window_index!(index)
    link = new_command!("link-window", ["-d", "-s", source.id, "-t", target])
    refusal = Server.probe_command({:literal, @grouped_reply})
    guarded_membership(session, @ungrouped_session, link, refusal)
  end

  defp build(:link_window, _source, _destination, _options),
    do: invalid!([:destination], "expected an exact session reference")

  defp build(:unlink_window, %Ref{id: {session, index, window}}, _value, _options) do
    target = session <> ":" <> window_index!(index)

    # Match the tuple in tmux's queue so a reused index cannot select another window.
    binding =
      ~S"#{==:#{session_id}:#{window_index}:#{window_id}," <> target <> ":" <> window <> "}"

    unlink = new_command!("unlink-window", ["-t", target])
    grouped = Server.probe_command({:literal, @grouped_reply})
    stale = Server.probe_command({:literal, @stale_link_reply})

    ungrouped = guarded_membership(target, @ungrouped_session, unlink, grouped)
    guarded_membership(target, binding, ungrouped, stale)
  end

  defp guarded_membership(target, condition, command, refusal) do
    new_command!("if-shell", [
      "-F",
      "-t",
      target,
      condition,
      Command.render(command),
      Command.render(refusal)
    ])
  end

  @doc false
  def wait_for_command(channel, mode \\ :wait), do: wait_for_command!(channel, mode)

  defp wait_for_command!(channel, mode) do
    unless is_binary(channel) and Regex.match?(@wait_channel, channel),
      do:
        invalid!([:channel], "expected a channel matching [A-Za-z0-9_.:@][A-Za-z0-9_.:@-]{0,127}")

    flags =
      case mode do
        :wait -> []
        :signal -> ["-S"]
        :lock -> ["-L"]
        :unlock -> ["-U"]
        _ -> invalid!([:options, :mode], "expected :wait, :signal, :lock or :unlock")
      end

    new_command!("wait-for", flags ++ ["--", channel])
  end

  defp layout!(preset) when is_atom(preset) do
    case Map.fetch(@layout_presets, preset) do
      {:ok, name} -> name
      :error -> invalid!([:layout], "expected a supported layout preset atom or layout string")
    end
  end

  defp layout!(layout) when is_binary(layout) and byte_size(layout) in 1..4096 do
    if :binary.match(layout, [<<0>>, "\n", "\r"]) == :nomatch,
      do: layout,
      else: invalid!([:layout], "expected a NUL- and newline-free layout string")
  end

  defp layout!(_layout),
    do: invalid!([:layout], "expected a layout preset atom or 1..4096-byte layout string")

  defp window_index!(index) when is_integer(index) and index in 0..2_147_483_647,
    do: Integer.to_string(index)

  defp window_index!(_index),
    do: invalid!([:index], "expected an integer window index in 0..2147483647")

  defp name!(name) do
    unless is_binary(name) and byte_size(name) in 1..1024 and String.valid?(name) and
             not Regex.match?(~r/\p{Cc}/u, name),
           do: invalid!([:name], "expected 1..1024 UTF-8 bytes without control characters")

    Format.literal(name)
  end

  defp cwd_args(nil), do: []
  defp cwd_args(cwd), do: ["-c", Format.literal(bytes!(cwd, [:options, :cwd]))]

  defp pane_command!(:default, _helper), do: []
  defp pane_command!(:empty, _helper), do: [""]

  defp pane_command!({:shell, text}, _helper) do
    bytes!(text, [:options, :command, :shell])

    if text == "",
      do:
        invalid!(
          [:options, :command, :shell],
          "expected a nonempty shell command"
        )

    [text]
  end

  defp pane_command!({:argv, argv}, helper) do
    path = [:options, :command, :argv]

    case command_arguments!(argv, path) do
      [] -> invalid!(path, "expected 1..64 argv entries including a nonempty executable")
      ["" | _] -> invalid!(path ++ [0], "expected a nonempty executable")
      [program] -> [Native.executable(helper), "--exec-one", program]
      arguments -> arguments
    end
  end

  defp pane_command!(_command, _helper),
    do:
      invalid!(
        [:options, :command],
        "expected :default, :empty, {:shell, bytes} or {:argv, arguments}"
      )

  defp command_arguments!(argv, path) do
    unless bounded_list?(argv, 64),
      do: invalid!(path, "expected a list of at most 64 command arguments")

    Enum.each(Enum.with_index(argv), fn {argument, index} ->
      bytes!(argument, path ++ [index])
    end)

    argv
  end

  defp line(:last), do: "-"
  defp line(n) when is_integer(n) and n in -32_768..32_767, do: Integer.to_string(n)

  defp line(_value),
    do: invalid!([:options, :end_line], "expected :last or an integer in -32768..32767")

  defp flag(true, flag, _key), do: [flag]
  defp flag(false, _flag, _key), do: []
  defp flag(_value, _flag, key), do: invalid!([:options, key], "expected true or false")

  defp bounded_list?([], _remaining), do: true

  defp bounded_list?([_head | tail], remaining) when remaining > 0,
    do: bounded_list?(tail, remaining - 1)

  defp bounded_list?(_value, _remaining), do: false

  defp bytes!(value, path) do
    unless is_binary(value) and :binary.match(value, <<0>>) == :nomatch,
      do: invalid!(path, "expected NUL-free bytes")

    value
  end

  defp new_command!(name, args) do
    Command.new(name, args)
  rescue
    error in ArgumentError -> invalid!([:command], Exception.message(error))
  end

  defp validate_argv!(command) do
    Command.argv(command)
    :ok
  rescue
    error in ArgumentError -> invalid!([:command], Exception.message(error))
  end

  defp invalid!(path, reason) do
    raise Error,
      kind: :invalid_command,
      phase: :validation,
      certainty: :no_write,
      path: path,
      details: %{reason: reason}
  end

  defp key?(key) when is_binary(key) and byte_size(key) <= 32 do
    case Regex.run(~r/\A((?:(?:C|M|S)-){0,3})(.+)\z/, key) do
      [_, prefixes, base] ->
        modifiers = String.split(prefixes, "-", trim: true)

        function_key = Regex.match?(~r/\AF(?:[1-9]|1[0-2])\z/, base)

        Enum.uniq(modifiers) == modifiers and
          cond do
            modifiers == [] -> base in @keys or function_key
            modifiers == ["C"] and Regex.match?(~r/\A[a-z@\[\\\]\^_? ]\z/, base) -> true
            modifiers == ["M"] and byte_size(base) == 1 and base >= " " and base <= "~" -> true
            true -> base in @modified_keys or function_key
          end

      _ ->
        false
    end
  end

  defp key?(_key), do: false

  defp prepare_targeted(_server, _command, :same_client), do: :ok

  defp prepare_targeted(server, command, _verification) do
    with {:ok, _payload} <- Server.prepare_command(server, command),
         {:ok, _payload} <- Server.prepare_command(server, Probe.profile_command()),
         do: :ok
  end

  defp execute_targeted(server, :capture, target, command, options, deadline) do
    case Keyword.get(options, :verify, :preflight) do
      :same_client -> capture_on_one_client(server, target, command, options, deadline)
      :preflight -> capture_with_preflight(server, target, command, options, deadline)
    end
  end

  defp execute_targeted(server, kind, target, command, _options, deadline) do
    with :ok <- identify(server, target, deadline),
         do: execute(server, kind, command, deadline)
  end

  defp identify(server, target, deadline) do
    with {:ok, _release, pid} <- Probe.profile(server, deadline),
         :ok <- validate_instance(target, pid) do
      :ok
    else
      {:error, error} -> {:error, %{error | certainty: :no_write}}
    end
  end

  defp validate_instance(target, pid) when is_integer(pid) do
    with {:ok, instance} <- ProcessIdentity.read(pid), do: Ref.validate(target, instance)
  end

  # tmux runs both commands on one client. A socket replacement cannot put a
  # different daemon's screen behind the first daemon's identity response.
  @header_bytes 64
  @hook_check_bytes 65_536

  defp capture_on_one_client(server, target, capture, options, deadline) do
    identity = Server.probe_command(:daemon_identity)
    {command, proof} = qualify_capture(capture, [identity], target, options)
    limit = Keyword.get(options, :max_bytes, 65_536)

    with {:ok, _payload} <- Server.prepare_command(server, command),
         {:ok, %{stdout: row}} <-
           Server.run(server, identity, deadline: deadline, max_stdout_bytes: @header_bytes),
         {:ok, {pid, _started} = expected} <- Probe.decode_daemon_identity(row),
         :ok <- validate_instance(target, pid) do
      case read_capture(server, command, proof, deadline, limit + @header_bytes) do
        {:ok, output} ->
          with {:ok, screen} <- verified_screen(output.stdout, target, expected, limit) do
            command_result({:ok, %{output | stdout: screen}}, :capture)
          end

        {:error, %Error{} = error} ->
          # An unsuccessful reply has no verified daemon identity.
          command_result(
            {:error, %{error | details: Map.delete(error.details, :stdout)}},
            :capture
          )
      end
    else
      {:error, %Error{kind: :stale_target} = error} ->
        {:error, %{error | certainty: :observed}}

      {:error, _} = error ->
        error
    end
  end

  defp capture_with_preflight(server, target, capture, options, deadline) do
    {command, proof} = qualify_capture(capture, [], target, options)
    limit = Keyword.get(options, :max_bytes, 65_536)

    with {:ok, _payload} <- Server.prepare_command(server, command),
         :ok <- identify(server, target, deadline) do
      server
      |> read_capture(command, proof, deadline, limit)
      |> preflight_evidence(proof, limit)
      |> command_result(:capture)
    end
  end

  defp qualify_capture(capture, initial, target, options) do
    pane = target_string(target, options[:session])
    condition = ~S"#{==:#{pane_id}," <> target.id <> "}"
    fallback = if options[:verify] != :same_client, do: capture

    Probe.read_command(initial ++ [capture], "after-capture-pane", pane,
      condition: condition,
      fallback: fallback
    )
  end

  defp read_capture(server, command, proof, deadline, limit) do
    with {:ok, output} <-
           Server.run(server, command,
             deadline: deadline,
             max_stdout_bytes: limit + @hook_check_bytes
           ),
         {:ok, screen} <- Probe.read_reply(output.stdout, proof),
         {:ok, screen} <- screen_size(screen, limit) do
      {:ok, %{output | stdout: screen}}
    end
  end

  defp preflight_evidence(
         {:error, %Error{details: %{stdout: stdout} = details} = error},
         proof,
         limit
       )
       when stdout != "" do
    details =
      case Probe.read_reply(stdout, proof) do
        {:ok, screen} ->
          bytes = :binary.copy(binary_part(screen, 0, min(byte_size(screen), limit)))
          %{details | stdout: bytes}

        {:error, _} ->
          Map.delete(details, :stdout)
      end

    {:error, %{error | details: details}}
  end

  defp preflight_evidence(response, _proof, _limit), do: response

  defp verified_screen(bytes, target, expected, limit) do
    with [header, screen] when byte_size(header) < @header_bytes <- :binary.split(bytes, "\n"),
         {:ok, {pid, _started}} <- Probe.decode_daemon_identity(header <> "\n", expected),
         :ok <- validate_instance(target, pid) do
      screen_size(screen, limit)
    else
      {:error, error} -> {:error, %{error | certainty: :observed}}
      _ -> invalid_reply()
    end
  end

  defp screen_size(screen, limit) when byte_size(screen) <= limit, do: {:ok, screen}

  defp screen_size(_screen, _limit) do
    {:error,
     %Error{
       kind: :resource_limit,
       phase: :capture,
       certainty: :observed,
       details: %{reason: :stdout_bytes, cleanup: :retired}
     }}
  end

  defp execute(server, kind, command, deadline) do
    command_result(
      Server.run(server, command, deadline: deadline, max_stdout_bytes: 65_536),
      kind
    )
  end

  defp command_result(response, kind) do
    case response do
      {:ok, output} ->
        case decode(kind, output.stdout) do
          {:ok, value} ->
            {:ok,
             result(
               Map.merge(output, %{
                 outcome: :completed,
                 certainty: :acknowledged,
                 evidence: :process_exit
               }),
               :one_shot,
               value
             )}

          {:error, error} ->
            {:error, %{error | details: output}}
        end

      {:error, %Error{kind: :command_error, details: output}} ->
        {:ok,
         result(
           Map.merge(output, %{
             outcome: :failed,
             certainty: :observed,
             evidence: :process_exit
           }),
           :one_shot,
           nil
         )}

      error ->
        error
    end
  end

  defp decode(:capture, bytes), do: {:ok, bytes}

  defp decode(kind, @stale_link_reply <> "\n") when kind in [:unlink_window, :move_window],
    do: {:error, %Error{kind: :stale_target, phase: :command, certainty: :no_write}}

  defp decode(kind, @grouped_reply <> "\n")
       when kind in [:link_window, :unlink_window, :move_window],
       do: {:error, %Error{kind: :grouped_session, phase: :command, certainty: :no_write}}

  defp decode(kind, bytes) when kind in [:split, :new_session, :new_window] do
    with [line, ""] <- :binary.split(bytes, "\n"),
         [id, pid_text, started_text] <- :binary.split(line, "\t", [:global]),
         {:ok, _ref} <- Ref.new(created_entity(kind), id, "reply"),
         {:ok, pid} <- Codec.decode_field(pid_text <> "\n", :integer, min: 1, max: 2_147_483_647),
         {:ok, started} <- Codec.decode_field(started_text <> "\n", :integer, min: 1) do
      {:ok, {id, pid, started}}
    else
      _ -> invalid_reply()
    end
  end

  defp decode(_kind, ""), do: {:ok, :ok}
  defp decode(_kind, _bytes), do: invalid_reply()

  defp action_value(kind, %{outcome: :completed, lines: [id]})
       when kind in [:split, :new_session, :new_window],
       do: id

  defp action_value(_kind, %{outcome: :completed}), do: :ok
  defp action_value(_kind, _result), do: nil

  defp created_control_session(
         {:ok, %{outcome: :completed, transport: :control, value: id} = result},
         control
       ) do
    ref =
      case Control.server_instance(control) do
        instance when is_binary(instance) ->
          case Ref.new(:session, id, instance) do
            {:ok, ref} -> ref
            _ -> nil
          end

        _ ->
          nil
      end

    {:ok, %{result | value: %{id: id, ref: ref}}}
  end

  defp created_control_session(result, _control), do: result

  defp bind_created_session(
         {:ok, %{outcome: :completed, value: {id, pid, _started}} = result},
         %Server{daemon: owner} = server,
         deadline
       )
       when is_pid(owner) do
    ref =
      with {:ok, %{pid: ^pid, instance: instance}} <-
             LibTmux.Server.Daemon.control_identity(server, Deadline.remaining(deadline)),
           {:ok, ^instance} <- ProcessIdentity.read(pid),
           {:ok, ref} <- Ref.new(:session, id, instance) do
        ref
      else
        _ -> nil
      end

    {:ok, %{result | value: %{id: id, ref: ref}}}
  end

  defp bind_created_session(
         {:ok, %{outcome: :completed, value: {id, pid, started}} = result},
         %Server{} = server,
         deadline
       ) do
    ref =
      with {:ok, %{stdout: row}} <-
             Server.run(server, Server.probe_command(:daemon_identity),
               deadline: deadline,
               max_stdout_bytes: @header_bytes
             ),
           {:ok, {^pid, ^started}} <- Probe.decode_daemon_identity(row, {pid, started}),
           {:ok, instance} <- ProcessIdentity.read(pid),
           {:ok, ref} <- Ref.new(:session, id, instance) do
        ref
      else
        _ -> nil
      end

    {:ok, %{result | value: %{id: id, ref: ref}}}
  end

  defp bind_created_session(result, _server, _deadline), do: result

  defp created_value(
         {:ok, %{outcome: :completed, transport: :control, value: id} = result},
         kind,
         %Ref{server_instance: instance}
       )
       when kind in [:split, :new_window] do
    {:ok, ref} = Ref.new(created_entity(kind), id, instance)
    {:ok, %{result | value: %{id: id, ref: ref}}}
  end

  defp created_value(
         {:ok, %{outcome: :completed, value: {id, pid, _started}} = result},
         kind,
         %Ref{server_instance: instance}
       )
       when kind in [:split, :new_window] do
    ref =
      with {:ok, ^instance} <- ProcessIdentity.read(pid),
           {:ok, ref} <- Ref.new(created_entity(kind), id, instance) do
        ref
      else
        _ -> nil
      end

    {:ok, %{result | value: %{id: id, ref: ref}}}
  end

  defp created_value({:ok, %{outcome: :completed, value: id} = result}, kind, _target)
       when kind in [:split, :new_session, :new_window],
       do: {:ok, %{result | value: %{id: id, ref: nil}}}

  defp created_value(result, _kind, _target), do: result

  defp created_entity(:split), do: :pane
  defp created_entity(:new_session), do: :session
  defp created_entity(:new_window), do: :window

  defp result(result, lane, value),
    do: %{
      outcome: result.outcome,
      certainty: result.certainty,
      evidence: result.evidence,
      transport: lane,
      value: value,
      details: result
    }

  defp failure(kind), do: {:error, %Error{kind: kind, phase: :validation, certainty: :no_write}}

  defp invalid_reply,
    do: {:error, %Error{kind: :invalid_reply, phase: :parse, certainty: :acknowledged}}
end
