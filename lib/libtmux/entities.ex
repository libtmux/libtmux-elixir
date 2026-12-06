defmodule LibTmux.Session do
  @moduledoc """
  An immutable session observation with explicit actions. Attachment retains tmux's client count.

  ## What is on here

  A Session is a value captured in a `LibTmux.Snapshot`. Relationship functions
  read the snapshot you pass; actions take a `LibTmux.Ref` and a Server or
  Control connection. Start with these groups:

  **Finding the session.** Select sessions from a captured snapshot, or look one
  up by its exact ID. Neither contacts tmux. An ID that was not captured returns
  `{:error, error}` with kind `:not_found`. Turn the session into a reference
  tied to the server incarnation that supplied it, ready for an action.

  - Select: `LibTmux.Snapshot.sessions/1`
  - By ID: `LibTmux.Snapshot.fetch/3`
  - Reference: `LibTmux.Ref.from_observation/1`

  **Looking inside a session.** Read windows, panes and the active window from the
  snapshot, without I/O. A window linked more than once appears once, and a
  covered empty relation returns an empty selection. An invalid or stale
  identity, or a relationship the snapshot did not capture, raises
  `LibTmux.Error`. For per-session window indexes use `LibTmux.Snapshot.related/4`
  with `:window_links`.

  - Windows: `windows/2`
  - Panes: `panes/2`
  - Focused: `active_window/2`

  **Creating a window.** Create a named detached window in the session through
  one-shot execution. The completed value holds the new ID with `ref: nil`;
  capture a fresh observation to obtain a reference. A Control connection is
  unsupported, and a missing server is not started.

  - Create: `new_window/4`
  - Raise on failure: `new_window!/4`

  **Renaming.** Rename the session through a Server or a Control connection.
  A name holds 1..1024 UTF-8 bytes with no control characters, and tmux still
  normalizes it. Observations you already hold keep the old name.

  - Rename: `rename/4`
  - Raise on failure: `rename!/4`

  **Killing.** Kill the session and the windows and panes only it holds,
  through a Server. A Control connection returns `unsupported_transport`.
  Killing the last session ends a server that exits when empty.

  - Kill: `kill/3`
  - Raise on failure: `kill!/3`
  """
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    name: :unloaded,
    attached_count: :unloaded,
    attached: :unloaded
  ]

  @typedoc "A session with explicit field coverage and an attachment count separate from its Boolean projection."
  @type t :: %__MODULE__{
          id: String.t(),
          server_instance: String.t(),
          name: LibTmux.Schema.observed(String.t()),
          attached_count: LibTmux.Schema.observed(non_neg_integer()),
          attached: LibTmux.Schema.observed(boolean())
        }

  @doc """
  Returns a selection of captured physical windows in first-link order.

  Repeated links to a window contribute it once. For membership indexes use
  `LibTmux.Snapshot.related/4` with `:window_links`.

  The supplied snapshot owns all returned fields and relationships. Only the
  session's ID and incarnation are used; its other fields may be older.
  Invalid or stale identities and missing source/relationship coverage raise
  `LibTmux.Error`. A covered empty relation returns an empty selection.
  No I/O occurs. The selection retains the supplied snapshot for filtering;
  relationship predicates still validate their whole captured source domain.
  Use `Enum.to_list/1` when only the list is needed.

  ## Examples

      iex> alias LibTmux.{Selection, Session, Snapshot}
      iex> rows = %{session: [%{id: "$0"}], window: [%{id: "@7"}],
      ...>   window_link: [%{session_id: "$0", window_id: "@7", index: 0, active: true},
      ...>     %{session_id: "$0", window_id: "@7", index: 3, active: false}],
      ...>   pane: [%{id: "%9", window_id: "@7"}]}
      iex> {:ok, snapshot} = Snapshot.new(rows,
      ...>   server_instance: "example", captured_from: 0, captured_until: 0,
      ...>   complete: [:window_link, :pane],
      ...>   fields: %{window_link: [:session_id, :window_id, :active], pane: [:window_id]})
      iex> {:ok, session} = Snapshot.fetch(snapshot, :session, "$0")
      iex> {:ok, window} = Session.windows(snapshot, session) |> Selection.one()
      iex> window.id
      "@7"
      iex> Session.panes(snapshot, session) |> Enum.map(& &1.id)
      ["%9"]
      iex> Session.active_window(snapshot, session) == window
      true
  """
  @spec windows(LibTmux.Snapshot.t(), t()) :: LibTmux.Selection.t(LibTmux.Window.t())
  def windows(snapshot, session),
    do: LibTmux.Snapshot.related_observation(snapshot, :session, session, :windows)

  @doc """
  Returns a selection of captured physical panes in numeric pane-ID order.

  Linked windows contribute their panes once. Identity, coverage, empty-selection
  and no-I/O behavior follow `windows/2`, which includes a worked example.
  """
  @spec panes(LibTmux.Snapshot.t(), t()) :: LibTmux.Selection.t(LibTmux.Pane.t())
  def panes(snapshot, session),
    do: LibTmux.Snapshot.related_observation(snapshot, :session, session, :panes)

  @doc """
  Returns the captured active physical window, or `nil` when none is active.

  Multiple active links raise `LibTmux.Error`, even when they name the same
  window. Unrelated sessions do not affect this lookup. Identity, coverage
  and no-I/O behavior follow `windows/2`, which includes a worked example.
  """
  @spec active_window(LibTmux.Snapshot.t(), t()) :: LibTmux.Window.t() | nil
  def active_window(snapshot, session),
    do: LibTmux.Snapshot.related_observation(snapshot, :session, session, :active_window)

  @doc """
  Creates a named detached window in an exact session through one-shot execution.

  Returns `{:ok, result}` on completion, with `%{id: window_id, ref: nil}`
  as its value. Capture a fresh observation for a bound reference. The session
  reference is checked against the answering server before dispatch, with
  the usual one-shot check/use race. Missing servers are not started.
  Control connections are unsupported. tmux permits duplicate window names.

  Names, `timeout`, `cwd` and explicit `command` forms follow
  `LibTmux.Server.new_session/3`. The new window uses tmux's next available
  index in this session. Existing observations remain unchanged.

  ## Examples

  ```elixir
  alias LibTmux.Session

  command = {:argv, ["/bin/cat"]}
  Session.new_window(server, session_ref, "logs", command: command)
  ```
  """
  @spec new_window(LibTmux.Server.t(), LibTmux.Ref.t(), binary(), [
          LibTmux.Action.creation_option()
        ]) ::
          {:ok, LibTmux.Action.result(LibTmux.Action.creation_value())}
          | {:error, LibTmux.Action.error()}
  def new_window(server, ref, name, options \\ []),
    do: LibTmux.Action.run(:new_window, server, ref, name, options)

  @doc "Returns the created window value when `new_window/4` completes; raises the original error otherwise."
  @spec new_window!(LibTmux.Server.t(), LibTmux.Ref.t(), binary(), [
          LibTmux.Action.creation_option()
        ]) ::
          LibTmux.Action.creation_value()
  def new_window!(server, ref, name, options \\ []),
    do: server |> new_window(ref, name, options) |> LibTmux.Action.unwrap()

  @doc """
  Renames an exact session; returns `{:ok, result}` on command completion.

  Names contain 1..1024 UTF-8 bytes without Unicode control characters (Cc).
  Format syntax remains literal;
  tmux still normalizes names (including dollar/backslash escaping, and dots
  and colons on older releases). The only option is `timeout`, which defaults
  to 5000ms.
  Old observations stay unchanged. See `LibTmux.Action` for outcome semantics.

  ## Examples

  ```elixir
  alias LibTmux.Session

  Session.rename(server, session_ref, "work")
  ```
  """
  @spec rename(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [
          LibTmux.Control.call_option()
        ]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def rename(connection, ref, name, options \\ []),
    do: LibTmux.Action.run(:rename_session, connection, ref, name, options)

  @doc "Returns `:ok` when `rename/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec rename!(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [
          LibTmux.Control.call_option()
        ]) :: :ok
  def rename!(connection, ref, name, options \\ []),
    do: connection |> rename(ref, name, options) |> LibTmux.Action.unwrap()

  @doc """
  Kills an exact session through one-shot execution.

  Returns `{:ok, result}` on command completion. The only option is `timeout`, 5000ms by default. The reference is
  checked against the answering server before dispatch, with the usual one-shot
  check/use race. A reference to something that is already gone returns
  `{:error, %LibTmux.Action.CompletionError{}}` with the original evidence.
  Control connections return `unsupported_transport` before any I/O: a
  connection cannot kill what it is attached to. Observations you already hold
  keep describing the session.

  ## Examples

  ```elixir
  alias LibTmux.Session

  Session.kill(server, session_ref)
  ```
  """
  @spec kill(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(connection, ref, options \\ []),
    do: LibTmux.Action.run(:kill_session, connection, ref, nil, options)

  @doc "Returns `:ok` when `kill/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) :: :ok
  def kill!(connection, ref, options \\ []),
    do: connection |> kill(ref, options) |> LibTmux.Action.unwrap()
end

defmodule LibTmux.Window do
  @moduledoc """
  An immutable physical window with explicit actions, independent of session membership and index.

  ## What is on here

  A Window is a physical window captured in a `LibTmux.Snapshot`. Its session
  index and active state belong to a `LibTmux.WindowLink`, so one Window can
  belong to several sessions. Start with these groups:

  **Finding the window.** Select windows from a captured snapshot, or look one
  up by its exact ID. Neither contacts tmux. An ID that was not captured returns
  `{:error, error}` with kind `:not_found`. Turn the window into a reference
  tied to the server incarnation that supplied it, ready for an action.

  - Select: `LibTmux.Snapshot.windows/1`
  - By ID: `LibTmux.Snapshot.fetch/3`
  - Reference: `LibTmux.Ref.from_observation/1`

  **Looking inside a window.** Read its panes from the snapshot, in numeric
  pane-ID order and without I/O. An invalid or stale identity, or a relationship
  the snapshot did not capture, raises `LibTmux.Error`. To find the sessions
  that hold the window, select its links.

  - Panes: `panes/2`
  - Links: `LibTmux.Snapshot.window_links/1`

  **Renaming.** Rename the window across all its memberships through a Server or
  a Control connection. A name holds 1..1024 UTF-8 bytes with no control
  characters, and tmux still normalizes it. The optional `session:` reference
  requires membership in that session; it does not pick a link index.

  - Rename: `rename/4`
  - Raise on failure: `rename!/4`

  **Sharing.** Link this physical window at a specific session index through
  a Server. Use `LibTmux.WindowLink.unlink/3` to remove one membership.

  - Link: `link/5`
  - Raise on failure: `link!/5`

  **Resizing.** Set this physical window's width or height in cells through
  either transport. Read a fresh snapshot to observe the result.

  - Resize: `resize/3`
  - Raise on failure: `resize!/3`

  **Killing.** Kill the window, with its panes, in every session that links it,
  through a Server. A Control connection returns `unsupported_transport`.

  - Kill: `kill/3`
  - Raise on failure: `kill!/3`
  """
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    name: :unloaded,
    width: :unloaded,
    height: :unloaded,
    layout: :unloaded,
    zoomed: :unloaded
  ]

  @typedoc "A physical window; session index and active-window state belong to a WindowLink."
  @type t :: %__MODULE__{
          id: String.t(),
          server_instance: String.t(),
          name: LibTmux.Schema.observed(String.t()),
          width: LibTmux.Schema.observed(non_neg_integer()),
          height: LibTmux.Schema.observed(non_neg_integer()),
          layout: LibTmux.Schema.observed(String.t()),
          zoomed: LibTmux.Schema.observed(boolean())
        }

  @doc """
  Returns a selection of captured physical panes in numeric pane-ID order.

  Uses the supplied snapshot and validates the window's ID and incarnation.
  Identity, coverage, empty-selection and no-I/O behavior follow
  `LibTmux.Session.windows/2`.

  ## Examples

      iex> alias LibTmux.{Selection, Snapshot, Window}
      iex> rows = %{window: [%{id: "@0"}], pane: [
      ...>   %{id: "%10", window_id: "@0"}, %{id: "%2", window_id: "@0"}]}
      iex> {:ok, snapshot} = Snapshot.new(rows,
      ...>   server_instance: "example", captured_from: 0, captured_until: 0,
      ...>   complete: [:pane], fields: %{pane: [:id, :window_id]})
      iex> {:ok, window} = Snapshot.fetch(snapshot, :window, "@0")
      iex> Window.panes(snapshot, window) |> Enum.map(& &1.id)
      ["%2", "%10"]
      iex> {:ok, pane} = Window.panes(snapshot, window)
      ...> |> Selection.where(id: "%2") |> Selection.one()
      iex> pane.id
      "%2"
  """
  @spec panes(LibTmux.Snapshot.t(), t()) :: LibTmux.Selection.t(LibTmux.Pane.t())
  def panes(snapshot, window),
    do: LibTmux.Snapshot.related_observation(snapshot, :window, window, :panes)

  @doc """
  Renames an exact physical window across all its memberships.

  Returns `{:ok, result}` on command completion; unsuccessful outcomes return
  `{:error, %LibTmux.Action.CompletionError{}}` with their original evidence.

  Names contain 1..1024 UTF-8 bytes without Unicode control characters (Cc),
  with literal format syntax.
  tmux still applies name normalization, including dollar/backslash escaping.
  Control characters fail before I/O on both transports. Optional `session: session_ref` requires
  membership in that exact session; it does not select a captured link index.
  `timeout` defaults to 5000ms. See `LibTmux.Action` for transport and outcomes.

  ## Examples

  ```elixir
  alias LibTmux.Window

  Window.rename(control, window_ref, "editor")
  ```
  """
  @spec rename(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def rename(connection, ref, name, options \\ []),
    do: LibTmux.Action.run(:rename_window, connection, ref, name, options)

  @doc "Returns `:ok` when `rename/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec rename!(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [LibTmux.Action.option()]) ::
          :ok
  def rename!(connection, ref, name, options \\ []),
    do: connection |> rename(ref, name, options) |> LibTmux.Action.unwrap()

  @doc """
  Links an exact physical window at the given index in an exact session.

  The two references must name the same live server incarnation. The index
  is in 0..2147483647. tmux preserves the active window and reports a failed
  outcome if the destination index is occupied. The window and its panes
  remain shared across their memberships.

  This action uses a Server. A Control connection returns
  `:unsupported_transport`. A grouped destination returns `:grouped_session`
  because tmux synchronizes membership across sessions in the group. The
  default timeout is 5000ms. An incarnation check precedes the native
  action and leaves the usual one-shot check/use race.

  See the [worked example](one-shot-actions.html#share-a-physical-window).
  """
  @spec link(
          LibTmux.Action.connection(),
          LibTmux.Ref.t(),
          LibTmux.Ref.t(),
          0..2_147_483_647,
          [LibTmux.Action.membership_option()]
        ) :: {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def link(connection, window, destination, index, options \\ []),
    do: LibTmux.Action.run(:link_window, connection, window, {destination, index}, options)

  @doc "Returns `:ok` for a completed link or raises the action error."
  @spec link!(
          LibTmux.Action.connection(),
          LibTmux.Ref.t(),
          LibTmux.Ref.t(),
          0..2_147_483_647,
          [LibTmux.Action.membership_option()]
        ) :: :ok
  def link!(connection, window, destination, index, options \\ []),
    do: connection |> link(window, destination, index, options) |> LibTmux.Action.unwrap()

  @doc """
  Requests an absolute width, height or both for an exact physical window.

  Supply `width:` and `height:` in 1..10000 terminal cells. Omit either size
  to preserve that dimension under tmux's layout rules. tmux sets the window
  size policy to manual. An optional `session:` reference requires the window
  to be linked to that session. Both transports return action completion
  evidence. Capture again to observe the resulting geometry.

  See the [worked example](one-shot-actions.html).
  """
  @spec resize(LibTmux.Action.connection(), LibTmux.Ref.t(), [LibTmux.Action.resize_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def resize(connection, ref, options),
    do: LibTmux.Action.run(:resize_window, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed window resize or raises the action error."
  @spec resize!(LibTmux.Action.connection(), LibTmux.Ref.t(), [LibTmux.Action.resize_option()]) ::
          :ok
  def resize!(connection, ref, options),
    do: connection |> resize(ref, options) |> LibTmux.Action.unwrap()

  @doc """
  Kills an exact window through one-shot execution.

  Returns `{:ok, result}` on command completion. Optional `session: session_ref` requires membership in that exact session and `timeout` defaults to 5000ms. Killing a window removes it from every session that links it. The reference is
  checked against the answering server before dispatch, with the usual one-shot
  check/use race. A reference to something that is already gone returns
  `{:error, %LibTmux.Action.CompletionError{}}` with the original evidence.
  Control connections return `unsupported_transport` before any I/O: a
  connection cannot kill what it is attached to. Observations you already hold
  keep describing the window.

  ## Examples

  ```elixir
  alias LibTmux.Window

  Window.kill(server, window_ref)
  ```
  """
  @spec kill(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(connection, ref, options \\ []),
    do: LibTmux.Action.run(:kill_window, connection, ref, nil, options)

  @doc "Returns `:ok` when `kill/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) :: :ok
  def kill!(connection, ref, options \\ []),
    do: connection |> kill(ref, options) |> LibTmux.Action.unwrap()
end

defmodule LibTmux.WindowLink do
  @moduledoc """
  An observed session/index/window binding with an explicit unlink action.

  A binding identifies a slot and physical window, with the same key after
  the same window is relinked there. Capture again to see any changes.
  """
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    session_id: :unloaded,
    window_id: :unloaded,
    index: :unloaded,
    active: :unloaded
  ]

  @typedoc "A captured session/index/window binding, including its session-relative active state."
  @type t :: %__MODULE__{
          id: {String.t(), non_neg_integer(), String.t()},
          server_instance: String.t(),
          session_id: LibTmux.Schema.observed(String.t()),
          window_id: LibTmux.Schema.observed(String.t()),
          index: LibTmux.Schema.observed(non_neg_integer()),
          active: LibTmux.Schema.observed(boolean())
        }

  @doc """
  Removes one observed session/index/window binding.

  tmux checks the full tuple and unlinks in the same command queue. A missing
  or reoccupied slot returns `:stale_target`. tmux refuses removal of
  the physical window's final link, and may close a session that loses its
  sole window while the window remains linked elsewhere.

  This action uses a Server with the usual incarnation check/use race.
  A Control connection returns `:unsupported_transport`. A grouped session
  returns `:grouped_session`, since unlinking would also change its peers.
  The default timeout is 5000ms. A newly created binding with the same
  tuple is indistinguishable from the original.

  See the [worked example](one-shot-actions.html#share-a-physical-window).
  """
  @spec unlink(LibTmux.Action.connection(), LibTmux.Ref.t(), [LibTmux.Action.membership_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def unlink(connection, ref, options \\ []),
    do: LibTmux.Action.run(:unlink_window, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed unlink or raises the action error."
  @spec unlink!(LibTmux.Action.connection(), LibTmux.Ref.t(), [
          LibTmux.Action.membership_option()
        ]) :: :ok
  def unlink!(connection, ref, options \\ []),
    do: connection |> unlink(ref, options) |> LibTmux.Action.unwrap()
end

defmodule LibTmux.Pane do
  @moduledoc """
  An immutable physical pane with explicit actions. It belongs to a window; text may be empty.

  ## What is on here

  A Pane is a value captured in a `LibTmux.Snapshot`. Actions take a
  `LibTmux.Ref` and a Server or Control connection. Start with these groups:

  **Finding the pane.** Select panes from a captured snapshot, or look one up by
  its exact ID. Neither contacts tmux. An ID that was not captured returns
  `{:error, error}` with kind `:not_found`. Turn the pane into a reference tied
  to the server incarnation that supplied it, ready for an action.

  - Select: `LibTmux.Snapshot.panes/1`
  - By ID: `LibTmux.Snapshot.fetch/3`
  - Reference: `LibTmux.Ref.from_observation/1`

  **Splitting.** Split the pane and get the new pane's ID in the completed value.
  A qualified Control connection also returns a bound reference; one-shot
  execution returns `ref: nil`. The defaults are a vertical, detached split at
  half size; options set the axis, size, directory and command.

  - Split: `split/3`
  - Raise on failure: `split!/3`

  **Resizing.** Request an exact pane width or height in cells through either
  transport. tmux adjusts adjacent panes to fit the window.

  - Resize: `resize/3`
  - Raise on failure: `resize!/3`

  **Sending input.** Send literal bytes, up to 995 of them, without interpreting
  key names, or send named keys such as `"Enter"` and `"C-c"`. An unknown key
  name is rejected. Acknowledgement does not prove the program consumed the
  input.

  - Literal bytes: `send_text/4`, `send_text!/4`
  - Named keys: `send_keys/4`, `send_keys!/4`

  **Reading the screen.** Capture the rendered screen through one-shot
  execution; a Control connection returns `unsupported_transport`. Output over
  the byte limit is an error, never a partial screen. This reads screen state,
  not the program's original output stream.

  - Capture: `capture/3`
  - Raise on failure: `capture!/3`
  - Wait for literal text: `wait_for_text/4`, `wait_for_text!/4`

  **Killing.** Kill the pane through a Server. A Control connection returns
  `unsupported_transport`. Killing the last pane of a window removes the window.

  - Kill: `kill/3`
  - Raise on failure: `kill!/3`
  """
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    window_id: :unloaded,
    index: :unloaded,
    active: :unloaded,
    dead: :unloaded,
    width: :unloaded,
    height: :unloaded,
    pid: :unloaded,
    current_command: :unloaded,
    current_path: :unloaded,
    title: :unloaded,
    exit_status: :unloaded
  ]

  @typedoc """
  A physical pane; PID and exit status can be known absent, with separate coverage sentinels.

  `pid` is `nil` when tmux reports no PID. A reported PID or its absence does
  not establish process liveness or cleanup.
  """
  @type t :: %__MODULE__{
          id: String.t(),
          server_instance: String.t(),
          window_id: LibTmux.Schema.observed(String.t()),
          index: LibTmux.Schema.observed(non_neg_integer()),
          active: LibTmux.Schema.observed(boolean()),
          dead: LibTmux.Schema.observed(boolean()),
          width: LibTmux.Schema.observed(non_neg_integer()),
          height: LibTmux.Schema.observed(non_neg_integer()),
          pid: LibTmux.Schema.observed(non_neg_integer() | nil),
          current_command: LibTmux.Schema.observed(String.t()),
          current_path: LibTmux.Schema.observed(String.t()),
          title: LibTmux.Schema.observed(String.t()),
          exit_status: LibTmux.Schema.observed(non_neg_integer() | nil)
        }

  @typedoc "A created pane ID; `ref` is bound for qualified control and `nil` for one-shot."
  @type split_value :: %{id: String.t(), ref: LibTmux.Ref.t() | nil}

  @typedoc "Split geometry and process arguments."
  @type split_option ::
          LibTmux.Action.option()
          | {:axis, :horizontal | :vertical}
          | {:size, {:cells, 1..32_767} | {:percent, 1..99}}
          | {:before | :detached, boolean()}
          | {:cwd, binary()}
          | {:command,
             :default
             | :empty
             | {:shell, binary()}
             | {:argv, nonempty_list(binary())}}
  @typedoc "Bounded one-shot screen capture; line numbers are relative to the visible screen, with negative history offsets."
  @type capture_option ::
          LibTmux.Action.option()
          | {:start_line, -32_768..32_767}
          | {:end_line, -32_768..32_767 | :last}
          | {:join_lines, boolean()}
          | {:max_bytes, 0..1_048_576}
          | {:verify, :preflight | :same_client}

  @typedoc "Capture options plus the literal match and polling interval."
  @type text_wait_option ::
          capture_option()
          | {:match, :substring | :line}
          | {:interval, 1..600_000}

  @doc """
  Splits an exact pane and returns its ID and optional bound reference as `value`.

  A completed value contains `id` and `ref`. Qualified control binds the reference.
  Use it for another action without recapturing. It identifies the pane in
  that server incarnation, contains no fresh fields and does not reserve its
  lifetime. Closing the connection does not invalidate the reference while
  the pane and server remain. One-shot execution does not establish this
  binding and returns `ref: nil`. Unsuccessful outcomes return
  `{:error, %LibTmux.Action.CompletionError{}}` with the original result.

  Defaults: vertical split, half size, detached, after the target, and tmux's
  session default shell/command and directory. `axis: :horizontal` places panes
  side by side; `size: {:percent, n}` uses `-l n%` on every supported release.
  Optional `cwd` is literal format text. Choose `command: :default`, `:empty`,
  `{:shell, nonempty_bytes}` or `{:argv, [program | arguments]}`. Shell text
  uses the session's configured shell; argv uses `execvp` semantics, including
  PATH lookup and executable-text fallback. Empty argv/program and empty
  explicit shell text are rejected. At most 64 argv entries and the existing
  command byte bounds apply; bytes must be NUL-free.

  Singleton argv uses the packaged helper to preserve exactly one argument.
  It replaces itself with the pane program. tmux retains the helper path in
  `pane_start_command`; commandless respawn requires that installation to
  remain available. See [command forms](one-shot-actions.html#command-forms).
  Split acknowledgement does not prove program startup or completion.

  `session: session_ref` selects exact membership/context, not a WindowLink
  index. `timeout` defaults to 5000ms. No snapshot is changed; capture again
  when a new observation is needed. See `LibTmux.Action` for outcomes and the
  one-shot identity check/use limitation.

  ## Examples

  ```elixir
  alias LibTmux.Pane

  {:ok, %{value: %{ref: created}}} =
    Pane.split(control, pane_ref, axis: :horizontal, size: {:percent, 30})
  Pane.send_text(control, created, "hello")
  ```
  """
  @spec split(LibTmux.Action.connection(), LibTmux.Ref.t(), [split_option()]) ::
          {:ok, LibTmux.Action.result(split_value())} | {:error, LibTmux.Action.error()}
  def split(connection, ref, options \\ []),
    do: LibTmux.Action.run(:split, connection, ref, nil, options)

  @doc "Returns the created pane value when `split/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec split!(LibTmux.Action.connection(), LibTmux.Ref.t(), [split_option()]) ::
          split_value()
  def split!(connection, ref, options \\ []),
    do: connection |> split(ref, options) |> LibTmux.Action.unwrap()

  @doc """
  Requests an absolute width, height or both for an exact pane.

  Supply `width:` and `height:` in 1..10000 terminal cells. tmux unzooms the
  window and constrains each requested dimension to the available layout.
  Optional `session:` requires the pane's window to be linked to that
  session. Both transports return action completion evidence. Capture
  again to observe the resulting geometry.

  See the [worked example](one-shot-actions.html).
  """
  @spec resize(LibTmux.Action.connection(), LibTmux.Ref.t(), [LibTmux.Action.resize_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def resize(connection, ref, options),
    do: LibTmux.Action.run(:resize_pane, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed pane resize or raises the action error."
  @spec resize!(LibTmux.Action.connection(), LibTmux.Ref.t(), [LibTmux.Action.resize_option()]) ::
          :ok
  def resize!(connection, ref, options),
    do: connection |> resize(ref, options) |> LibTmux.Action.unwrap()

  @doc """
  Sends 0..995 literal bytes to an exact pane, without interpreting key names.

  Hex-key encoding preserves NUL and invalid UTF-8. Empty input sends nothing.
  Both transports use the same limit, fitting tmux 3.8's command argument
  ceiling. Larger inputs fail validation before I/O; calls are never split.
  The terminal's line discipline, active mode and application still determine
  how input is handled; acknowledgement does not prove program consumption.
  Options and outcomes follow `LibTmux.Action`. For named keys use `send_keys/4`.

  ## Examples

  ```elixir
  alias LibTmux.Pane

  Pane.send_text(control, pane_ref, "printf 'hello'")
  ```
  """
  @spec send_text(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [
          LibTmux.Action.option()
        ]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def send_text(connection, ref, bytes, options \\ []),
    do: LibTmux.Action.run(:send_text, connection, ref, bytes, options)

  @doc "Returns `:ok` when `send_text/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec send_text!(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [
          LibTmux.Action.option()
        ]) :: :ok
  def send_text!(connection, ref, bytes, options \\ []),
    do: connection |> send_text(ref, bytes, options) |> LibTmux.Action.unwrap()

  @doc """
  Sends 1..128 named keys to an exact pane; unknown names are rejected.

  Supports Enter, Space, Tab, BTab, BSpace, Escape, arrows, Home, End, PageUp,
  PageDown, Insert, Delete and F1..F12. Distinct C-, M- and S- modifiers may
  prefix arrows, Home/End, PageUp/PageDown, Insert/Delete and F1..F12. Also
  accepts C-a..C-z, conventional ASCII control punctuation, and M- plus one
  printable ASCII character. Unsupported combinations such as S-a and C-Enter
  fail before admission; tmux could otherwise type their spelling as text.
  Options and outcomes follow `LibTmux.Action`.

  ## Examples

  ```elixir
  alias LibTmux.Pane

  Pane.send_keys(control, pane_ref, ["Enter", "C-c"])
  ```
  """
  @spec send_keys(LibTmux.Action.connection(), LibTmux.Ref.t(), [String.t()], [
          LibTmux.Action.option()
        ]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def send_keys(connection, ref, keys, options \\ []),
    do: LibTmux.Action.run(:send_keys, connection, ref, keys, options)

  @doc "Returns `:ok` when `send_keys/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec send_keys!(LibTmux.Action.connection(), LibTmux.Ref.t(), [String.t()], [
          LibTmux.Action.option()
        ]) :: :ok
  def send_keys!(connection, ref, keys, options \\ []),
    do: connection |> send_keys(ref, keys, options) |> LibTmux.Action.unwrap()

  @doc """
  Captures bounded screen bytes through explicit one-shot execution.

  Returns `{:ok, result}` with bytes as `value` after acknowledged completion
  and native retirement. Failed commands return
  `{:error, %LibTmux.Action.CompletionError{}}` with native exit status,
  stderr and retirement evidence. A failed preflight capture includes bounded
  stdout if it is empty or the hook check qualifies it as screen bytes.
  Defaults: visible lines 0 through `:last`, no line joining, 65536 stdout
  bytes, 65536 stderr bytes and 5000ms. `:last` is accepted only for `end_line`.
  Negative line numbers include history;
  tmux clamps the requested range to available lines. Output overflow is an
  error, never a successful partial screen. This observes rendered screen
  state, not the program's original output stream.

  Keep the native `if-shell`, `list-commands`, `show-hooks`, and
  `capture-pane` commands unaliased. tmux still runs applicable hooks.
  The [one-shot read hook rules](LibTmux.Server.html#module-one-shot-read-hooks)
  apply to `after-capture-pane`. The output budget allows another 64 KiB
  for the hook check, plus any identity reply.

  By default, `verify: :preflight` checks the incarnation before capture.
  With `verify: :same_client`, a bounded passive probe reads the daemon PID
  and start time. The capture client checks the pane ID, then reads the
  daemon identity and screen on that same client. The identity must match
  the probe, and the Linux incarnation must match the reference before and
  after capture. Both reads share one deadline. The byte limit applies to
  the screen.

  A Control argument returns `unsupported_transport`: arbitrary screen bytes
  are not qualified for shared control framing. No fallback occurs.

  ## Examples

  ```elixir
  alias LibTmux.Pane

  Pane.capture(server, pane_ref, start_line: -100, max_bytes: 131_072)
  ```
  """
  @spec capture(LibTmux.Action.connection(), LibTmux.Ref.t(), [capture_option()]) ::
          {:ok, LibTmux.Action.result(binary())}
          | {:error, LibTmux.Error.t() | LibTmux.Action.CompletionError.t()}
  def capture(connection, ref, options \\ []),
    do: LibTmux.Action.run(:capture, connection, ref, nil, options)

  @doc "Returns screen bytes when `capture/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec capture!(LibTmux.Action.connection(), LibTmux.Ref.t(), [capture_option()]) ::
          binary()
  def capture!(connection, ref, options \\ []),
    do: connection |> capture(ref, options) |> LibTmux.Action.unwrap()

  @doc """
  Polls an exact pane through one-shot capture and returns the first matching screen.

  The result has the same bounded bytes and capture evidence as `capture/3`.
  `text` is 1..1048576 literal bytes. The default `match: :substring` searches
  the captured bytes. `match: :line` requires one whole newline-delimited
  line and rejects newlines in `text`. A match can be on the first screen.
  To wait for an application receipt, choose text that typed input cannot
  echo. The result observes the screen and carries no program exit status.

  Range, byte and verification options follow `capture/3`. The default interval
  is 100ms after a nonmatching capture. Identity checks, capture calls and intervals
  share the original `timeout`, which defaults to 5000ms. Native retirement
  can take its separate cleanup allowance. A Control connection returns
  `unsupported_transport` before I/O.

  An unmatched deadline returns `LibTmux.Error` with kind `:timeout` and phase
  `:wait_for_text`. Its `details` include `expected`, `match`, `attempts`,
  `elapsed_ms` and `last_screen`. The last screen is `nil` until a capture
  completes. If a capture itself times out, its phase and transport evidence
  remain in the error with the wait details under `details.text_wait`. Other
  capture failures, including a missing pane, propagate with their evidence.

  See the [worked receipt example](one-shot-actions.html).
  """
  @spec wait_for_text(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [text_wait_option()]) ::
          {:ok, LibTmux.Action.result(binary())}
          | {:error, LibTmux.Error.t() | LibTmux.Action.CompletionError.t()}
  def wait_for_text(connection, ref, text, options \\ []),
    do: LibTmux.Action.wait_for_text(connection, ref, text, options)

  @doc "Returns matching screen bytes or raises the error from `wait_for_text/4`."
  @spec wait_for_text!(LibTmux.Action.connection(), LibTmux.Ref.t(), binary(), [
          text_wait_option()
        ]) ::
          binary()
  def wait_for_text!(connection, ref, text, options \\ []),
    do: connection |> wait_for_text(ref, text, options) |> LibTmux.Action.unwrap()

  @doc """
  Kills an exact pane through one-shot execution.

  Returns `{:ok, result}` on command completion. Optional `session: session_ref` requires the pane's window to belong to that exact session and `timeout` defaults to 5000ms. The reference is
  checked against the answering server before dispatch, with the usual one-shot
  check/use race. A reference to something that is already gone returns
  `{:error, %LibTmux.Action.CompletionError{}}` with the original evidence.
  Control connections return `unsupported_transport` before any I/O: a
  connection cannot kill what it is attached to. Observations you already hold
  keep describing the pane.

  ## Examples

  ```elixir
  alias LibTmux.Pane

  Pane.kill(server, pane_ref)
  ```
  """
  @spec kill(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(connection, ref, options \\ []),
    do: LibTmux.Action.run(:kill_pane, connection, ref, nil, options)

  @doc "Returns `:ok` when `kill/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(LibTmux.Server.t(), LibTmux.Ref.t(), [LibTmux.Action.option()]) :: :ok
  def kill!(connection, ref, options \\ []),
    do: connection |> kill(ref, options) |> LibTmux.Action.unwrap()
end

defmodule LibTmux.Client do
  @moduledoc "An immutable attached-client observation, keyed by validated client name."
  @enforce_keys [:id, :server_instance]
  defstruct [
    :id,
    :server_instance,
    session_id: :unloaded,
    pid: :unloaded,
    width: :unloaded,
    height: :unloaded,
    control_mode: :unloaded
  ]

  @typedoc "An attached client; a known absent height is distinct from unloaded or unavailable coverage."
  @type t :: %__MODULE__{
          id: String.t(),
          server_instance: String.t(),
          session_id: LibTmux.Schema.observed(String.t()),
          pid: LibTmux.Schema.observed(non_neg_integer()),
          width: LibTmux.Schema.observed(non_neg_integer()),
          height: LibTmux.Schema.observed(non_neg_integer() | nil),
          control_mode: LibTmux.Schema.observed(boolean())
        }
end
