# Cheatsheet

Quick task-to-call reference for `libtmux`. All examples assume
`alias LibTmux.{Buffer, Control, Observation, Option, Pane, Query, Ref, Selection, Server, Session, Snapshot, Tracker, Window}`
or direct calls on the macro-free `LibTmux` facade.

## Start and connect

| Task | Call |
| --- | --- |
| Temporary private server | `Server.with_owned(fn server -> ... end)` |
| Persistent private server | `{:ok, server} = Server.start(env_policy: :minimal)` |
| Connect to existing server | `server = Server.new(socket: "/path/to/sock")` |
| Default tmux executable | Omit `:executable`; uses `System.find_executable("tmux")` |
| Check daemon capabilities | `{:ok, caps} = Server.capabilities(server)` |

## Read, filter, and project

| Task | Call |
| --- | --- |
| Single-entity projected read (1 cmd) | `Query.panes() \|> Query.select([:id, :active]) \|> Query.fetch!(server)` |
| Filtered projected read | `Query.windows() \|> Query.where(panes: [some: [active: true]]) \|> Query.fetch!(server)` |
| Full immutable snapshot | `snapshot = Server.snapshot!(server)` |
| Select exactly one item | `pane = snapshot \|> Snapshot.panes() \|> Selection.one!(active: true)` |
| Portable JSON filter | `Filter.from_wire(Pane, %{"version" => 1, "entity" => "pane", "where" => %{"active" => true}})` |
| Convert observation to Ref | `Ref.from_observation!(pane)` |

Most domain actions accept either an observation struct or a `Ref.t()` directly.

## Mutate sessions, windows, and panes

| Task | Call |
| --- | --- |
| Create session (returns ref) | `%{id: sid, ref: sref} = Server.new_session!(server, "work", command: {:argv, ["/bin/cat"]})` |
| Create window (returns ref) | `%{id: wid, ref: wref} = Session.new_window!(server, sref, "ed")` |
| Split pane (returns ref) | `%{id: pid, ref: pref} = Pane.split!(server, pane, axis: :horizontal)` |
| Type literal text | `:ok = Pane.send_text!(server, pref, "ls")` |
| Send named keys | `:ok = Pane.send_keys!(server, pref, ["Enter"])` |
| Wait for pane output | `{:ok, match} = Pane.wait_for_text(server, pref, "READY", timeout: 2_000)` |
| Capture rendered screen | `screen = Pane.capture!(server, pref)` |
| Layout / move / swap / rotate | `Window.select_layout!/3`, `Window.move!/4`, `Window.swap!/3`, `Window.rotate!/2` |
| Pane select / swap / respawn / clear | `Pane.select!/2`, `Pane.swap!/3`, `Pane.respawn!/3`, `Pane.clear_history!/2` |
| Read / write options and hooks | `Option.get!/3`, `Option.set!/4`, `Hook.show!/3`, `Hook.set!/4` |
| Binary-safe buffer (> 995 B) | `Buffer.set!(server, bytes, name: "clip")`, `Buffer.get!(server, name: "clip")` |

## Live events and retained snapshots

| Task | Call |
| --- | --- |
| Observe live notifications / output | `{:ok, obs} = Observation.start_link(server: server, session: sref)` |
| Register before acting | `{:ok, sub, cur} = Observation.register(obs, notify: self())` |
| Read with epoch + cursor | `{:ok, batch} = Observation.read(obs, sub, epoch: cur.epoch, after: cur.cursor, timeout: 2_000)` |
| Zero-I/O retained snapshot | `{:ok, trk} = Tracker.start_link(server: server, session: sref)` then `Tracker.snapshot(Tracker.table(trk))` |

## Managed control connection

```elixir
created_id =
  Control.with_connection!(
    [server: server, session: {:existing, sid}, lane: :host_qualified],
    fn control ->
      opts = [command: {:argv, ["/bin/cat"]}]
      %{ref: created} = Pane.split!(control, pane, opts)
      :ok = Pane.send_text!(control, created, "hello")
      created.id
    end
  )
```

Use `Control.with_connection!/2` to unwrap the callback value directly. Use
`Control.with_connection/2` when you need `{:ok, value}` vs `{:error, error}`.

## Return and error conventions

| Surface | Normal return | Error / non-completed |
| --- | --- | --- |
| Domain actions (`Pane.*`, `Window.*`, `Session.*`, `Buffer.*`) | `{:ok, value}` / `:ok` | `{:error, %LibTmux.Action.CompletionError{} \| %LibTmux.Error{}}` |
| Domain bang functions (`*!`) | `value` / `:ok` | Raises `CompletionError` or `Error` |
| `Selection.one/2` | `{:ok, item}` | `{:error, %LibTmux.Error{}}` |
| `Control.execute/3` / `Control.execute!/3` | `{:ok, outcome}` / `outcome` | Canonical `:failed`, `:skipped`, `:unknown` outcomes stay values |
| `Control.with_connection/2` | `{:ok, callback_value}` | `{:error, %LibTmux.Error{} \| %LibTmux.Control.ScopeFailure{}}` (`with_connection!/2` raises) |

## Safety notes

- On Linux tmux builds before `3.6` linked with `libutempter`, retained pane
  exits can stall until another `SIGCHLD` arrives. Check
  `caps.pane_exit_reporting.state` and see
  [distro pane-exit limits and safe logging](capabilities.md#distro-pane-exit-limits-and-safe-logging).
- Owned servers default to `env_policy: :minimal` so host secrets are not
  copied into tmux state. Never share raw `tmux -vv` logs without scrubbing
  environment lines.
