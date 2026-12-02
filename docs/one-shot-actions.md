# Create, split, rename, send input and capture

Create sessions and windows on an existing server, split panes, rename, send
input and capture screen contents with the domain helpers.

Use `LibTmux.Option` to set and read a named option on the server, a global
option set or an observed session, window or pane. Read the local setting, the
effective value or the inherited value explicitly. `LibTmux.Hook` sets a
trusted tmux command on a built-in hook and shows the command array.

- Pass a `LibTmux.Server` to choose one-shot execution.
- An action with a target reference first checks its captured server
  incarnation. That check leaves a check/use race; use
  [qualified control](managed-control.md) when a mutation must stay bound to a
  live connection.
- Keep the native `list-commands` command unaliased for the incarnation
  check. The check leaves configured hooks for the requested action to tmux.
- No action changes transport or retries with a positional target.

## Create

- `LibTmux.Server.new_session/3` creates a named detached session on an
  existing server. `LibTmux.Session.new_window/4` creates a named detached
  window in a referenced session.
- Both return the created ID with `ref: nil`. Capture again and pass the ID
  to `LibTmux.Snapshot.fetch_ref/3` to target the new object.
- Neither starts a missing daemon. Session creation reads no identity before
  dispatch.
- Both accept `timeout`, a literal `cwd` and the command forms below, except
  `:empty`.

## Run the example

This program renames a session and window, splits a pane, resizes the window
and a pane, then sends input and waits for the program's receipt. It starts a
private server with [`Server.with_owned/2`](owned-server.md), which stops it
afterward.
From a checkout, with tmux on `PATH`:

```console
$ mix run examples/one_shot_actions.exs
```

<!-- example: examples/one_shot_actions.exs -->

```elixir
alias LibTmux.{Pane, Ref, Selection, Server, Session, Snapshot, Window}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

receipt_program = ~S"""
stty -echo
printf 'READY\n'
IFS= read -r note || exit 1
printf 'SAVED 1\n'
exec /bin/cat
"""

Server.with_owned([executable: tmux], fn server ->
  {:ok, %{value: %{id: session_id}}} =
    Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})

  {:ok, snapshot} = Server.snapshot(server)
  session = snapshot |> Snapshot.sessions() |> Selection.one!(id: session_id)
  window = Session.active_window(snapshot, session)

  pane =
    snapshot
    |> Snapshot.panes()
    |> Selection.one!(window_id: window.id, active: true)

  {:ok, session_ref} = Ref.from_observation(session)
  {:ok, window_ref} = Ref.from_observation(window)
  {:ok, pane_ref} = Ref.from_observation(pane)

  Session.rename!(server, session_ref, "work")
  Window.rename!(server, window_ref, "editor", session: session_ref)
  :ok = Window.resize!(server, window_ref, width: 80, height: 28)

  %{id: created_id, ref: nil} =
    Pane.split!(server, pane_ref,
      axis: :horizontal,
      size: {:percent, 30},
      session: session_ref,
      command: {:argv, ["/bin/sh", "-c", receipt_program]}
    )

  :ok = Pane.resize!(server, pane_ref, width: 40, session: session_ref)
  {:ok, fresh} = Server.snapshot(server)
  {:ok, created_ref} = Snapshot.fetch_ref(fresh, :pane, created_id)
  Pane.wait_for_text!(server, created_ref, "READY", match: :line)
  :ok = Pane.send_text!(server, created_ref, "hello")
  :ok = Pane.send_keys!(server, created_ref, ["Enter"])
  receipt = "SAVED 1"

  screen =
    Pane.wait_for_text!(server, created_ref, receipt,
      match: :line,
      max_bytes: 4096
    )

  {:ok, %{name: "work"}} = Snapshot.fetch(fresh, :session, session.id)
  {:ok, resized} = Snapshot.fetch(fresh, :window, window.id)
  %{name: "editor", height: 28} = resized
  {:ok, %{width: 40}} = Snapshot.fetch(fresh, :pane, pane.id)
  before_split = Snapshot.fetch_ref(snapshot, :pane, created_id)
  {:error, %{kind: :not_found}} = before_split

  IO.puts(
    JSON.encode!(%{
      created_pane: created_id,
      captured_bytes: byte_size(screen),
      receipt: receipt
    })
  )
end)
```

<!-- /example -->

- Domain actions return `{:ok, result}` only when the command completes.
- Failed, skipped and unknown outcomes return
  `{:error, %LibTmux.Action.CompletionError{result: original_result}}` with the
  original evidence.
- Bang functions return the completed value or raise those errors. API and
  admitted execution errors keep their own types.
- The pane program disables terminal echo and prints `SAVED 1` after it reads
  a full line. The example waits for that screen line after sending Enter.
  A successful wait reports the screen as observed and the example prints its
  byte count alongside the receipt.
- [Return conventions](mental-model.md#return-conventions) compares this with
  `Control` and scoped callbacks.

| Task | Options and result |
| --- | --- |
| Create | `Server.new_session/3` or `Session.new_window/4`; named, detached creation on an existing server. Duplicate session names fail; duplicate window names are allowed. |
| Rename | `Session.rename/4` or `Window.rename/4`; 1..1024 UTF-8 bytes without Unicode control characters. tmux's name normalization remains version-dependent. |
| Split | `Pane.split/3`; vertical, half size and detached by default. Horizontal places panes side by side. Percent sizes use `-l N%`. `value` contains the pane `id` and `ref: nil`. |
| Resize | `Pane.resize/3` or `Window.resize/3`; request a width, height or both in cells. Read the resulting geometry from a fresh snapshot. |
| Literal input | `Pane.send_text/4`; 0..995 bytes, including NUL and invalid UTF-8. It never parses key names. More than 995 fails before any I/O. |
| Named input | `Pane.send_keys/4`; 1..128 supported names. Unsupported spellings fail before dispatch. See the API for modifiers. |
| Screen capture | `Pane.capture/3` reads visible lines by default, with a 64 KiB screen limit and negative offsets for history. `verify: :same_client` compares a bounded passive identity probe with the daemon identity on the client that checks the exact pane and reads the screen. Overflow returns an error. |
| Screen wait | `Pane.wait_for_text/4`; poll the same bounded screen until it contains literal bytes. Use `match: :line` for a whole receipt line. A wait timeout includes the last completed screen. |

All actions default to one 5000ms budget.

- The library never splits a call into several mutations. Send larger input
  in batches of your own and handle partial delivery.
- A physical window can belong to several sessions. `session:` binds the
  action to membership in that session; it does not reserve a `WindowLink`
  index.
- A disappeared target fails. Old snapshots stay unchanged, and a returned
  ID does not refresh the graph.
- `details` keeps bounded transport evidence. A nonzero one-shot client exit
  is a failed outcome with its exit status; it does not prove that no side
  effect occurred.
- `LibTmux.Action` and the [advanced example](advanced-execution.md) cover
  lower-level results.

## Share a physical window

Link a window at two indexes in a second session with `Window.link/5`.
Read the complete session/index/window binding before calling
`WindowLink.unlink/3`. The program removes index 7 and checks that index 8
still refers to the same physical window.

```console
$ mix run examples/window_membership.exs
```

<!-- example: examples/window_membership.exs -->

```elixir
alias LibTmux.{Ref, Selection, Server, Session, Snapshot, Window, WindowLink}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  opts = [command: {:argv, ["/bin/cat"]}]
  %{id: north} = Server.new_session!(server, "north", opts)
  %{id: south} = Server.new_session!(server, "south", opts)
  initial = Server.snapshot!(server)

  window = Session.active_window(initial, initial.sessions[north])
  {:ok, source} = Ref.from_observation(window)
  {:ok, destination} = Ref.from_observation(initial.sessions[south])

  :ok = Window.link!(server, source, destination, 7)
  :ok = Window.link!(server, source, destination, 8)
  shared = Server.snapshot!(server)

  {:ok, link} = Snapshot.fetch(shared, :window_link, {south, 7, window.id})
  {:ok, membership} = Ref.from_observation(link)
  :ok = WindowLink.unlink!(server, membership)

  remaining =
    server
    |> Server.snapshot!()
    |> Snapshot.window_links()
    |> Selection.where(session_id: south, window_id: window.id)
    |> Enum.map(& &1.index)

  [8] = remaining
  IO.puts(JSON.encode!(%{shared_indexes: remaining}))
end)
```

<!-- /example -->

An occupied destination returns a native failure. Unlinking a missing or
reoccupied slot returns `:stale_target`. Unlink refuses the window's final
link. Grouped sessions return `:grouped_session` because tmux synchronizes
their window slots.

## Command forms

Use explicit intent when a pane command is assembled dynamically:

| `command` | Meaning |
| --- | --- |
| `:default` or omitted | Use the session default command/shell. |
| `:empty` | Split only: create a pane without a shell or program. |
| `{:shell, "program \| another_program"}` | Interpret nonempty text through the session's configured shell. |
| `{:argv, ["/path/to/program"]}` | Execute with exactly one argv entry. |
| `{:argv, ["program", "argument with spaces"]}` | Preserve each argv entry; use tmux's PATH lookup. |

- Argv follows `execvp`, including its shell fallback for executable text
  files.
- Empty argv, an empty program, empty shell text and NUL bytes fail before
  dispatch.
- Command byte ceilings include any adapter overhead. Other arguments may be
  empty or hold any non-NUL bytes.
- Adding or removing an argument never turns an argv list into shell text.

A singleton argv runs through the packaged native helper, which replaces
itself with the program without forking:

- tmux records the helper path in `pane_start_command` and reuses it for
  commandless respawn. Keep the installation in place while you need that.
- The program runs under tmux ownership, beyond the caller's lifetime.
- An acknowledged split can still be followed by a startup failure.
