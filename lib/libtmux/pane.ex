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

  **Splitting.** Split the pane and get the new pane's ID and verified bound
  reference on either transport (or `ref: nil` if post-create incarnation
  confirmation fails). The defaults are a vertical, detached split at half
  size; options set the axis, size, directory and command.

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

  **Selecting, swapping, respawning and clearing history.** Manage pane focus,
  position, scrollback and process lifecycle.

  - Select: `select/3`, `select!/3`
  - Swap: `swap/4`, `swap!/4`
  - Respawn: `respawn/3`, `respawn!/3`
  - Clear history: `clear_history/3`, `clear_history!/3`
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

  @typedoc "A pane reference or captured pane observation."
  @type target :: LibTmux.Ref.t() | t()

  @typedoc "A created pane ID and its verified bound reference, or `nil` when incarnation could not be confirmed."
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

  A completed value contains `id` and `ref`. Both qualified control and
  one-shot execution bind `ref` when daemon incarnation is confirmed; if
  post-create confirmation fails, `ref` is `nil`. Use it for another action
  without recapturing. It identifies the pane in that server incarnation,
  contains no fresh fields and does not reserve its lifetime. Closing the
  connection does not invalidate the reference while the pane and server
  remain. Unsuccessful outcomes return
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
  @spec split(LibTmux.Action.connection(), target(), [split_option()]) ::
          {:ok, LibTmux.Action.result(split_value())} | {:error, LibTmux.Action.error()}
  def split(connection, ref, options \\ []),
    do: LibTmux.Action.run(:split, connection, ref, nil, options)

  @doc "Returns the created pane value when `split/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec split!(LibTmux.Action.connection(), target(), [split_option()]) ::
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
  @spec resize(LibTmux.Action.connection(), target(), [LibTmux.Action.resize_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def resize(connection, ref, options),
    do: LibTmux.Action.run(:resize_pane, connection, ref, nil, options)

  @doc "Returns `:ok` for a completed pane resize or raises the action error."
  @spec resize!(LibTmux.Action.connection(), target(), [LibTmux.Action.resize_option()]) ::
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
  @spec send_text(LibTmux.Action.connection(), target(), binary(), [
          LibTmux.Action.option()
        ]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def send_text(connection, ref, bytes, options \\ []),
    do: LibTmux.Action.run(:send_text, connection, ref, bytes, options)

  @doc "Returns `:ok` when `send_text/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec send_text!(LibTmux.Action.connection(), target(), binary(), [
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
  @spec send_keys(LibTmux.Action.connection(), target(), [String.t()], [
          LibTmux.Action.option()
        ]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def send_keys(connection, ref, keys, options \\ []),
    do: LibTmux.Action.run(:send_keys, connection, ref, keys, options)

  @doc "Returns `:ok` when `send_keys/4` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec send_keys!(LibTmux.Action.connection(), target(), [String.t()], [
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
  @spec capture(LibTmux.Server.t(), target(), [capture_option()]) ::
          {:ok, LibTmux.Action.result(binary())}
          | {:error, LibTmux.Error.t() | LibTmux.Action.CompletionError.t()}
  def capture(connection, ref, options \\ []),
    do: LibTmux.Action.run(:capture, connection, ref, nil, options)

  @doc "Returns screen bytes when `capture/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec capture!(LibTmux.Server.t(), target(), [capture_option()]) ::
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
  @spec wait_for_text(LibTmux.Server.t(), target(), binary(), [text_wait_option()]) ::
          {:ok, LibTmux.Action.result(binary())}
          | {:error, LibTmux.Error.t() | LibTmux.Action.CompletionError.t()}
  def wait_for_text(connection, ref, text, options \\ []),
    do: LibTmux.Action.wait_for_text(connection, ref, text, options)

  @doc "Returns matching screen bytes or raises the error from `wait_for_text/4`."
  @spec wait_for_text!(LibTmux.Server.t(), target(), binary(), [
          text_wait_option()
        ]) ::
          binary()
  def wait_for_text!(connection, ref, text, options \\ []),
    do: connection |> wait_for_text(ref, text, options) |> LibTmux.Action.unwrap()

  @typedoc "Options for `swap/4`."
  @type swap_option :: {:timeout, 1..600_000} | {:detached, boolean()}

  @typedoc "Options for `respawn/3`."
  @type respawn_option ::
          LibTmux.Action.option()
          | {:kill_running, boolean()}
          | {:cwd, binary()}
          | {:command, :default | {:shell, binary()} | {:argv, nonempty_list(binary())}}

  @doc "Selects an exact pane through a Server or qualified Control connection."
  @spec select(LibTmux.Action.connection(), target(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def select(connection, ref, options \\ []),
    do: LibTmux.Action.run(:select_pane, connection, ref, nil, options)

  @doc "Returns `:ok` when `select/3` completes; raises otherwise."
  @spec select!(LibTmux.Action.connection(), target(), [LibTmux.Action.option()]) :: :ok
  def select!(connection, ref, options \\ []),
    do: connection |> select(ref, options) |> LibTmux.Action.unwrap()

  @doc "Swaps two exact physical panes on the same server incarnation."
  @spec swap(LibTmux.Action.connection(), target(), target(), [swap_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def swap(connection, source, destination, options \\ []),
    do: LibTmux.Action.run(:swap_pane, connection, source, destination, options)

  @doc "Returns `:ok` when `swap/4` completes; raises otherwise."
  @spec swap!(LibTmux.Action.connection(), target(), target(), [swap_option()]) :: :ok
  def swap!(connection, source, destination, options \\ []),
    do: connection |> swap(source, destination, options) |> LibTmux.Action.unwrap()

  @doc "Restarts the command in an exact pane through one-shot execution."
  @spec respawn(LibTmux.Server.t(), target(), [respawn_option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def respawn(server, ref, options \\ []),
    do: LibTmux.Action.run(:respawn_pane, server, ref, nil, options)

  @doc "Returns `:ok` when `respawn/3` completes; raises otherwise."
  @spec respawn!(LibTmux.Server.t(), target(), [respawn_option()]) :: :ok
  def respawn!(server, ref, options \\ []),
    do: server |> respawn(ref, options) |> LibTmux.Action.unwrap()

  @doc "Clears scrollback history for an exact pane."
  @spec clear_history(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def clear_history(server, ref, options \\ []),
    do: LibTmux.Action.run(:clear_history, server, ref, nil, options)

  @doc "Returns `:ok` when `clear_history/3` completes; raises otherwise."
  @spec clear_history!(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) :: :ok
  def clear_history!(server, ref, options \\ []),
    do: server |> clear_history(ref, options) |> LibTmux.Action.unwrap()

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
  @spec kill(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) ::
          {:ok, LibTmux.Action.result(:ok)} | {:error, LibTmux.Action.error()}
  def kill(connection, ref, options \\ []),
    do: LibTmux.Action.run(:kill_pane, connection, ref, nil, options)

  @doc "Returns `:ok` when `kill/3` completes; raises API errors or `LibTmux.Action.CompletionError` otherwise."
  @spec kill!(LibTmux.Server.t(), target(), [LibTmux.Action.option()]) :: :ok
  def kill!(connection, ref, options \\ []),
    do: connection |> kill(ref, options) |> LibTmux.Action.unwrap()
end
