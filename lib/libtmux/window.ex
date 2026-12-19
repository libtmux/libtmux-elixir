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

  **Selecting, moving, swapping and rotating.** Change active window, layout,
  index, position or pane rotation.

  - Select: `select/3`, `select!/3`
  - Layout: `select_layout/4`, `select_layout!/4`
  - Move: `move/5`, `move!/5`
  - Swap: `swap/4`, `swap!/4`
  - Rotate: `rotate/3`, `rotate!/3`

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

  @typedoc "A window reference or captured physical window observation."
  @type target :: LibTmux.Ref.t() | t()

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
  @spec rename(LibTmux.Action.connection(), target(), binary(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def rename(connection, ref, name, options \\ []),
    do: LibTmux.Action.run(:rename_window, connection, ref, name, options)

  @doc "Returns `:ok` when `rename/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec rename!(LibTmux.Action.connection(), target(), binary(), [LibTmux.Action.option()]) ::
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
          LibTmux.Server.t(),
          target(),
          LibTmux.Session.target(),
          0..2_147_483_647,
          [LibTmux.Action.membership_option()]
        ) :: {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def link(connection, window, destination, index, options \\ []),
    do: LibTmux.Action.run(:link_window, connection, window, {destination, index}, options)

  @doc "Returns `:ok` for a completed link or raises the action error."
  @spec link!(
          LibTmux.Server.t(),
          target(),
          LibTmux.Session.target(),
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
  @spec resize(LibTmux.Action.connection(), target(), [LibTmux.Action.resize_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def resize(connection, ref, options),
    do: LibTmux.Action.run(:resize_window, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed window resize or raises the action error."
  @spec resize!(LibTmux.Action.connection(), target(), [LibTmux.Action.resize_option()]) ::
          :ok
  def resize!(connection, ref, options),
    do: connection |> resize(ref, options) |> LibTmux.Action.unwrap()

  @typedoc "A preset tmux layout name or explicit layout string."
  @type layout ::
          :even_horizontal
          | :even_vertical
          | :main_horizontal
          | :main_vertical
          | :tiled
          | binary()

  @typedoc "Options for `move/5`."
  @type move_option :: {:timeout, 1..600_000} | {:detached | :kill_existing, boolean()}

  @typedoc "Options for `swap/4`."
  @type swap_option :: {:timeout, 1..600_000} | {:detached, boolean()}

  @typedoc "Options for `rotate/3`."
  @type rotate_option :: LibTmux.Action.option() | {:direction, :down | :up}

  @doc "Selects an exact window through a Server or qualified Control connection."
  @spec select(LibTmux.Action.connection(), target(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def select(connection, ref, options \\ []),
    do: LibTmux.Action.run(:select_window, connection, ref, nil, options)

  @doc "Returns `:ok` when `select/3` completes; raises otherwise."
  @spec select!(LibTmux.Action.connection(), target(), [LibTmux.Action.option()]) :: :ok
  def select!(connection, ref, options \\ []),
    do: connection |> select(ref, options) |> LibTmux.Action.unwrap()

  @doc "Applies a preset or explicit tmux layout to an exact window."
  @spec select_layout(LibTmux.Action.connection(), target(), layout(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def select_layout(connection, ref, layout, options \\ []),
    do: LibTmux.Action.run(:select_layout, connection, ref, layout, options)

  @doc "Returns `:ok` when `select_layout/4` completes; raises otherwise."
  @spec select_layout!(LibTmux.Action.connection(), target(), layout(), [LibTmux.Action.option()]) ::
          :ok
  def select_layout!(connection, ref, layout, options \\ []),
    do: connection |> select_layout(ref, layout, options) |> LibTmux.Action.unwrap()

  @doc """
  Moves a window or observed link to `index` in `destination` session.

  A physical `LibTmux.Window` / `LibTmux.Ref` (`:window`) is admitted on both
  `Server` and qualified `Control` connections. An observed `WindowLink` uses
  `if-shell` guards on `Server` to verify the source tuple and reject grouped
  sessions; passing a `WindowLink` on `Control` returns `:unsupported_transport`.
  """
  @spec move(
          LibTmux.Action.connection(),
          target() | LibTmux.WindowLink.target(),
          LibTmux.Session.target(),
          0..2_147_483_647,
          [move_option()]
        ) :: {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def move(connection, source, destination, index, options \\ []),
    do: LibTmux.Action.run(:move_window, connection, source, {destination, index}, options)

  @doc "Returns `:ok` when `move/5` completes; raises otherwise."
  @spec move!(
          LibTmux.Action.connection(),
          target() | LibTmux.WindowLink.target(),
          LibTmux.Session.target(),
          0..2_147_483_647,
          [move_option()]
        ) :: :ok
  def move!(connection, source, destination, index, options \\ []),
    do: connection |> move(source, destination, index, options) |> LibTmux.Action.unwrap()

  @doc "Swaps two exact physical windows on the same server incarnation."
  @spec swap(LibTmux.Server.t(), target(), target(), [swap_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def swap(connection, source, destination, options \\ []),
    do: LibTmux.Action.run(:swap_window, connection, source, destination, options)

  @doc "Returns `:ok` when `swap/4` completes; raises otherwise."
  @spec swap!(LibTmux.Server.t(), target(), target(), [swap_option()]) :: :ok
  def swap!(connection, source, destination, options \\ []),
    do: connection |> swap(source, destination, options) |> LibTmux.Action.unwrap()

  @doc "Rotates panes inside an exact window (`direction: :down | :up`, default `:down`)."
  @spec rotate(LibTmux.Server.t(), target(), [rotate_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def rotate(connection, ref, options \\ []),
    do: LibTmux.Action.run(:rotate_window, connection, ref, nil, options)

  @doc "Returns `:ok` when `rotate/3` completes; raises otherwise."
  @spec rotate!(LibTmux.Server.t(), target(), [rotate_option()]) :: :ok
  def rotate!(connection, ref, options \\ []),
    do: connection |> rotate(ref, options) |> LibTmux.Action.unwrap()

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
  @spec kill(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(connection, ref, options \\ []),
    do: LibTmux.Action.run(:kill_window, connection, ref, nil, options)

  @doc "Returns `:ok` when `kill/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) :: :ok
  def kill!(connection, ref, options \\ []),
    do: connection |> kill(ref, options) |> LibTmux.Action.unwrap()
end
