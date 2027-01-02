# Changelog

Notable changes to `libtmux`.

## Unreleased

### Added

- Accept tmux 3.8a and 3.8b. On both, capability discovery, `LibTmux.Program`
  and a borrowed `LibTmux.Control` start returned `unsupported_version`, and
  `LibTmux.Option` and `LibTmux.Hook` returned `unsupported_release`.
  `LibTmux.ReleaseMap` and `LibTmux.Settings` list both releases. (#278)
- Publish `capabilities.json` at the repository root for the libtmux
  documentation. It names the first tmux release behind `LibTmux.Program`
  (`program-argv` and `program-owned`, 3.8) and behind `LibTmux.Control` on a
  borrowed server (`control-mode`, 3.7), and is generated from the table the
  release gates read. (#216)
- An `unsupported_program_profile` error from `LibTmux.Program.capabilities/3`,
  `start/4` or `run/4` names the unmet claims, the observed and required
  releases and a remedy in its `details`, which were empty. (#278)

### Fixed

- **Behavior change:** `LibTmux.Program.start/4` and `run/4` start the
  program as leader of the pane's foreground process group, as tmux does. A
  program that signalled its own group, such as a shell with
  `trap 'kill 0' EXIT`, also ended the launcher, and its exit was lost. A
  command under `timeout` could not read the terminal, and a program that
  stopped itself was not resumed. `#{pane_current_command}` now names the
  program, and with `automatic-rename` the window takes its name too. `setsid`
  forks when it leads a group and exits 0 while `run/4` ends the command
  (finished in 0 of 10 runs on tmux 3.8, against 2 of 10 and 6 of 10 in two
  plain-pane runs of 10); use `setsid --wait`. A helper deployed through `:native_helper` must
  come from this build. (#278)
- `LibTmux.Program.start/4` and `run/4` prove the split receipt against this
  start's unique socket name in `#{pane_start_command}` and drop `:stdout`
  from `command_error` details. A user `command-error` hook printing
  `#{E:hook_flag_F}` for another pane with `run-shell true` could make the
  failed start kill a user pane or name another program's pane and leak a
  slot. (#278)
- `LibTmux.Program` holds the child on a release pipe until the supervisor
  sends `S <pid>\n` and bounds the supervisor's wait for the child's first
  report to five seconds. A program that killed `$PPID` immediately could
  otherwise fail startup with `:invalid_fork_receipt`. Signals are unblocked
  only after default handlers are restored. (#278)
- `c_src/owned_io.c` calls POSIX `setenv()` instead of XSI `putenv()` in the
  program launcher so the BSD branch compiles under `_POSIX_C_SOURCE 200809L`.
  (#278)
- `LibTmux.Program.close/2` returns the handle when its deadline passes during
  the cancellation, as it does for a later step. (#278)
- `LibTmux.Program` compares the pane's terminal and start command before it
  reads, types into or removes a pane. A hook of yours that waits, such as
  `window-renamed` with a foreground `run-shell`, also delays the library's
  own hook. If another client had respawned the pane with a command that had
  already ended, `screen/2` and `await/2` returned that command's text, and
  `close/2` and `run/4` removed its pane. The exit was the program's own. (#278)
- `LibTmux.Program` reads from the pane's exit status that it was respawned
  without a command, or emptied on tmux 3.8. A hook of yours that respawns
  panes, such as `pane-died` with `respawn-pane`, made `run/4` return `:ok`
  with an empty screen, because tmux runs no `pane-created` hook then. A
  helper deployed through `:native_helper` must come from this build. (#278)
- `LibTmux.Program.close/2` and `cancel/2` keep the exit of a program that
  ends at that moment. The cancellation could drop it, and `close/2` then
  returned `program_result_unproved` and kept the pane and the slot. (#278)
- `LibTmux.Program.close/2` frees the slot when the exit was lost together with
  the launcher, and when the tmux server has died. Both kept it until the
  process that started the program exited. (#278)
- `LibTmux.Program.screen/2`, `await/2` and `run/4` wait for tmux to record the
  end of the launcher. Between the closed terminal and that moment they
  returned `program_pane_unavailable` for the program's own pane. (#278)
- `LibTmux.Program.send_text/2`, `send_keys/2`, `screen/2`, `await/2` and
  `close/2` act right after they check the pane. An `after-display-message`
  hook of yours ran in between. If another client replaced the pane during
  it, the text went to that client's process. (#278)
- `LibTmux.Program.close/2` and `run/4` free the program's slot when another
  client respawned or emptied its pane. The slot stayed taken until the
  process that started the program exited, so after 16 such programs every
  start returned `program_capacity`. The error is still
  `program_pane_unavailable`. Its details now hold `pane_cleanup: :replaced`
  and no `handle`, because nothing is left to retry. (#278)
- `LibTmux.Program.start/4` and `run/4` send `env:` overrides to the launcher
  on its private socket. They were launcher arguments, so the process list
  showed their values to every local user and tmux kept them in
  `#{pane_start_command}`. Sixteen overrides of the largest size now start a
  program; they returned `invalid_program_argv`. A helper deployed through
  `:native_helper` must come from this build, as before. (#278)
- `LibTmux.Program.start/4` and `run/4` return `invalid_program_argv` before
  the split when the argv does not fit one tmux client message, about 3,800
  bytes. An argv up to 16,000 bytes passed validation and then failed as
  `command_error` or `invalid_command`. Match `invalid_program_argv` where
  code matched either kind for a long argv. (#278)

### Documentation

- Document the limits and screen contract of `LibTmux.Program` in its docs
  and in tables in `docs/owned-program-concept.md`: the 5,000 ms default of
  `run/4`, the 120-second program lifetime and signal, the 65,536-byte screen
  cap, VT and Unicode behavior verified against tmux 3.8, error kinds, closed
  known-release list (`3.8`, `3.8a`, `3.8b`), Linux-only runtime (no Windows
  or ConPTY support), and that the end of output can be missing from the
  screen while the exit stays exact. `examples/run_application.exs` no longer
  requires text on the screen and prints `exit=0 pane=removed`. (#278)

## libtmux 0.2.2 (2026-12-19)

### Fixed

- Remove hidden-module reference in `CHANGELOG.md` that caused
  `mix docs --warnings-as-errors` to fail during `v0.2.1` Hex publication.

### Changed

- Reuse `Common.response_limit/1` in `LibTmux.Query` instead of keeping a
  private copy.
- Add a tool catalogue table and a JSON-RPC `query_entities` example to
  `packages/mcp/README.md`.

## libtmux 0.2.1 (2026-12-18)

### Changed

- Replace unconditional 25 ms `:sweep` timers in `Control.Manager` and
  `Control.Router` with next-deadline scheduling (`idle?/2` produces 0 idle
  `:sweep` wakeups over 500 ms; explicit `:wake` signals from
  `Control.request_close/1` and `Control.admit/4` keep closure and abandoned
  lease cleanup prompt). Extract shared capture/query helpers and eagerly
  validate `:timeout` and `:deadline` in `Query.budget/2`. (#249)
- Reset and unblock `SIGCHLD` and termination signals via `sigprocmask` in
  `c_src/owned_io.c` children before `execve`/`execv`. Keep Linux `prctl`,
  `O_PATH`, `SO_PEERCRED`, and `pipe2` paths under `#if defined(__linux__)`
  and add a portable macOS/BSD C helper build using `setpgid`, process-group
  kills, and bounded `RLIMIT_NOFILE` fd cleanup (the Elixir runtime remains
  Linux-gated in `0.2.x`). (#250)
- Add `docs/cheatsheet.md`, group all 39 public modules in ExDoc
  (`mix.exs`), re-layer `LibTmux.Control` and `LibTmux.Action` moduledocs to
  lead with runnable examples, and document distro `libutempter` pane-exit
  limits and secret-safe `env_policy: :minimal` / `tmux -vv` logging. (#251)

## libtmux 0.2.0 (2026-12-18)

### Added

- Add `LibTmux.Observation` for bounded live control-mode notifications and
  pane output streaming with explicit register-before-action cursors, octal
  decoding, explicit gap reports, coalesced subscriber wakeups, epoch-checked
  reads across reconnects, `:stderr` read credit, and `terminal_ack` teardown.
  Attaches with `-f ignore-size` (or `-f ignore-size,no-output` when
  `output_panes: :none`) to avoid tmux 3.8 `CLIENT_READONLY` `send-keys`
  rejections. (#242)
- Add `LibTmux.Tracker`, an optional supervised owner of a retained
  `LibTmux.Snapshot` with zero-I/O ETS reads (`table/1`), epoch-fenced refresh
  tasks (cancelling stale in-flight tasks on `advance_epoch/1`), bounded
  observation drain loops, monitored borrowed observations, and
  capability-gated fallback polling when `pane_exit_reporting` is not
  `:qualified`. (#243)
- Upgrade `packages/mcp` with full tool annotations (accurate
  `idempotentHint` and `openWorldHint`), actionable error hints, projected
  `LibTmux.Query` backing for `list_sessions` and `list_panes`, frame-checked
  `query_entities`, `buffer_{list,get,set}`, and worker-backed
  `observation_{open,read,close}` with active 60-second expiry. (#244)

## libtmux 0.1.8 (2026-12-18)

### Added

- Add `LibTmux.Query` for explicit immutable projected reads (`new`, `sessions`,
  `windows`, `window_links`, `panes`, `clients`, `select`, `include`, `where`,
  `budget`, `snapshot`, `fetch`, `fetch_with_diagnostics`, and bang variants),
  cutting single-entity populated reads from 13 commands to 1 command while
  keeping escaped-v1 decoding, bounded overflow fallbacks, and partial-coverage
  checks. Add `LibTmux.query/1`, `LibTmux.fetch/3`, and `LibTmux.fetch!/3`
  delegates. (#240)

## libtmux 0.1.7 (2026-12-18)

### Added

- Add `Window.{select,select_layout,move,swap,rotate}`,
  `Pane.{select,swap,respawn,clear_history}`, `Server.wait_for/3`,
  `Server.wait_for_command/2`, and matching `LibTmux` facade delegates; update
  the `send_keys`, `watch_window`, `move_window`, and `set_layout` examples to
  remove raw `Command.new/2` calls. (#233)
- Add `LibTmux.Buffer.{set,get,paste,delete,list}` and bang variants for
  binary-safe payloads larger than 995 bytes using private `0700`/`0600` temp
  files. (#234)
- Admit `new_session`, `new_window`, `select_window`, `select_layout`,
  `move_window`, `select_pane`, and `swap_pane` on qualified `Control`
  connections, and enforce transport `@spec` agreement in
  `scripts/check_public_contracts.exs`. (#235)

### Changed

- Narrow one-shot-only action `@spec`s (`Window.link`, `WindowLink.unlink`,
  `Pane.capture`, `Pane.wait_for_text`, `LibTmux.capture`, and
  `LibTmux.wait_for_text`) to `LibTmux.Server.t()`. (#235)

## libtmux 0.1.6 (2026-12-18)

### Added

- Default `:executable` via `System.find_executable("tmux")` in `Server.new/1`,
  `Server.start/1`, and `Server.with_owned/1..2`, and add `env_policy`
  (`:minimal | :inherit`) defaulting to `:minimal` on owned servers so host
  secrets are not copied into tmux state. (#225)
- Add `LibTmux.Ref.new!/3` and `LibTmux.Ref.from_observation!/1`, accept
  observation structs or `LibTmux.Ref` directly across domain actions, options,
  and hooks, and return verified bound refs from one-shot `Server.new_session`,
  `Session.new_window`, and `Pane.split`. (#226)
- Add a macro-free `LibTmux` facade module, `Control.with_connection!/2`,
  `Server.capabilities!/2`, `Option.{get!,set!}`, and `Hook.{set!,show!}`.
  (#227)

### Changed

- Split `lib/libtmux/entities.ex` into per-module files, extract shared
  internal option validation, and redact `LibTmux.Program` and its startup
  struct in `Inspect`. (#224)
- Return `{:error, %LibTmux.Error{}}` from `Selection.one/2` and
  `Selection.one_or_nil/2` on invalid filter criteria and coverage errors to
  match their cardinality errors. (#227)

### Fixed

- Return `:timeout` instead of `:not_owned` when owned-daemon identity lookup
  times out, and raise timeout errors in `OwnedTmux.borrowed_control_skip/1`.
  (#224)

## libtmux 0.1.5 (2026-12-18)

### Added

- Report `pane_exit_reporting` on one-shot `Server.capabilities/2` results so
  callers can detect tmux `< 3.6` daemons linked with `libutempter` (plus
  static and unreadable executables) without signalling borrowed daemons. (#220)

### Fixed

- Wait for pane exit directly instead of relying on `pane-died` hooks in
  integration tests affected by `libutempter`-linked tmux builds, and preserve
  `OneShot.run/3` errors in `OwnedTmux`. (#219)

### Documentation

- Fence the remaining Elixir API docstring examples and the `libtmux.workspace`
  Mix task usage blocks so `libtmux.org` and HexDocs render them as
  highlighted code blocks.

### Maintenance

- Default Linux CI and release jobs to `ubuntu-24.04-arm`, run non-dispatch
  `plan` jobs with `jq` on `ubuntu-slim`, cache Mix and Hex build artifacts,
  parallelize maintainer script and packed example checks, and scope
  `docs.yml` concurrency to `publish`. (#212, #213)

## libtmux 0.1.4 (2026-12-06)

### Added

- Check native tmux prerequisites on the answering daemon with
  `Server.capabilities/2` or `Control.capabilities/2`. Optional server
  inventory reports native command names, aliases and usage for that daemon.
  See [daemon capabilities](docs/capabilities.md). (#94)
- Look up native commands, flags, settings, hooks and formats by tagged tmux
  release with `LibTmux.ReleaseMap`. (#148)
- Run literal argv to exit with `Program.run/4` on a private Linux tmux
  3.8 daemon. Use an owned handle to send input, read the bounded pane
  screen, cancel the application and retire its pane.
  See [owned applications](docs/owned-program-concept.md). (#139)
- Plan, apply and retire owned session layouts from versioned JSON on
  an explicit socket with the separate `libtmux_workspace` package. (#156)
- Sample a pane at stream open and on admitted reads. Stream responses
  report gaps when earlier samples have been overwritten. (#162)
- Inspect permitted tmux servers and apply authorized workspace plans over
  STDIO with the separate `libtmux_mcp` package. (#162)
- Look up an exact action reference in a captured snapshot with
  `LibTmux.Snapshot.fetch_ref/3`. (#143)
- Share a physical window at an exact session index with
  `LibTmux.Window.link/4` and remove an exact link with
  `LibTmux.WindowLink.unlink/3`. A link can also move an exact membership. (#146)
- Look up source-pinned option and hook names, scopes and value types
  by daemon release through `LibTmux.Settings`. (#160)
- Read and write named tmux options and hooks through `LibTmux.Option`
  and `LibTmux.Hook`, with exact target and scope validation. (#160)
- Ship a Linux escript with an embedded helper for a scoped private
  server or a sidecar for longer-lived commands. See
  [building and distribution](docs/ownership.md#building-and-distribution).
  (#161)
- Pass `verify: :same_client` to `LibTmux.Pane.capture/3` to bind a
  returned screen to the exact pane and daemon on one tmux client. (#163)
- Use `Server.snapshot_with_diagnostics/2` to inspect overflow and work
  in a capture, including failed attempts and bounded fallback reads. (#138)
- Wait for literal bytes or a complete line on a pane's bounded screen
  with `LibTmux.Pane.wait_for_text/4`. An expired wait returns its last
  completed screen. (#144)
- Request absolute cell dimensions with `LibTmux.Pane.resize/3` and
  `LibTmux.Window.resize/3` on a Server or qualified Control connection. (#145)

### Changed

- Wake `Program.run/4` when the native owner reports completion. The final
  screen read still waits for the retained pane. (#179)
- Read `:first_listed_release` in `Schema.fields/1` in place of `:since`.
  Derived fields return `nil` for the release. (#148)

### Fixed

- Refuse borrowed control on daemons without verified cleanup support before
  attaching. One-shot operations still support tmux 3.3.
  [Qualifying a borrowed server](docs/managed-control.md#borrowed-servers). (#5)

- Include OTP's `:crypto` application in Mix releases that use libtmux
  to start private servers. (#137)
- Retry `Program.close/2` after a lost removal reply. The handle retires
  when its daemon confirms the pane is gone. (#178)
- Keep the first failure and its stacktrace when the advanced capture
  example also fails to close. Set `LIBTMUX_EXAMPLE_TIMEOUT_MS` to change
  its control call budgets. (#150)
- Check the daemon incarnation for targeted one-shot actions and snapshots
  without running `after-display-message`. Native listing and mutation
  commands keep their configured hooks. (#146)
- Pane captures and option reads return `:unqualified_hook` when tmux hook
  output could be mistaken for the requested value. (#183)
- Return a complete empty graph from `LibTmux.Server.snapshot/2` when a live
  server has zero sessions. (#149)
- Apply per-window Workspace environment overrides on top of the tmux
  daemon’s environment. (#176)
- Read oversized pane listings in bounded batches under the existing
  response limit. (#138)
- Read MCP operation outcomes even when the journal exceeds the response
  limit. Observation pages account for JSON encoding before consuming their
  cursor. (#180, #181)
- Coalesce control Router retirement notices to keep the Manager's pending
  hints bounded across slot reuse. (#153)
- Run an owned Program when the server socket occupies all 107 usable bytes
  of a Linux Unix socket path. (#177)
- Build the Linux helper with read-only dependency sources by using a
  writable Mix build directory. (#161)
- Regenerate a cached helper with missing execute bits and honor a forced
  compile. (#161)

### Documentation

- Show `LibTmux.Server.with_owned/2` as a highlighted Elixir example in the
  API reference. (#170)
- Test an interactive program from the README by submitting a note and
  checking its receipt. Omit Enter to see the screen on timeout. (#133)
- Run the notebook example with `Pane.wait_for_text/4` to see the saved
  receipt or the last screen after a timeout. (#184)
- Show how to [compare two snapshots](docs/observations.md#compare-two-snapshots)
  to identify a removed window link and verify its window and panes remain.
  (#136)
- Run unreleased examples from a sibling core checkout and select it for the
  Workspace plan and apply commands. (#185, #186)
- List the supported Elixir and OTP patch floors and install Hex before
  compiling a development checkout. (#154)
- Follow a cursor and read an exact pane through STDIO with the
  [Go MCP client](https://github.com/libtmux/libtmux-elixir/blob/main/packages/mcp/client.md).
  (#182)
- Describe the retained-pane status and hook delay observed on Ubuntu's
  tmux 3.4 package with `libutempter`. (#152)
- Show how to build and relocate a Mix release for a [pane CLI](docs/ship-a-cli.md).
  (#137)
- Document the `:ok` result when another process calls `Server.stop/2`
  on an already retired owned server. (#159)
- Find the separate runtime capability probes, release metadata and MCP
  client entry points in the capability guide. (#188)
- Run standalone examples for typed navigation, rename observation, pane
  input, window creation, renaming, movement and layout. (#147)
- Explain how `Server.new/1` selects the surrounding tmux socket when the
  process inherits `TMUX`. (#187)
- Shorten the README server setup and link its executable guide, add the
  Markdown documentation index, and name the control-ownership sections. (#142)

### Development

- Run the Workspace and MCP test suites in every native Linux tmux CI cell.
  (#175)
- Run all discovered maintainer script tests in one CI step or locally
  with `elixir scripts/test.exs`. (#165)
- Fail maintainer entry points on compiler warnings and name failure
  stages or missing tmux data in packed checks. Test HexDocs responses
  in-process. Render maintainer guides in source and omit them from
  the Hex archive. (#158)
- Exercise socket selection and one-shot output limits with a native test
  child. A separate case measures a cold BEAM launch. (#151)
- Install source-built tmux in the native CI matrix with `libtmux/setup-tmux`.
  The contributor guide pins `mise-tmux` for the same releases locally.
  (#141)
- Document the borrowed-daemon failure seen in the tmux 3.3 and 3.3a
  control tests and the build details needed to compare results. (#167)
- Verify cold-start retirement by comparing the supervisor’s exit time with
  the API return on the same BEAM clock. (#5)
- Record when the Guardian sends and the test receives the suspended-router
  timeout notice. (#153)
- Signal the owned tmux client through a retained pidfd in queued-reply
  checks. Record TERM dispatch separately from prior retirement. (#157)
- Drain control replies before closing owned observer clients in fixture
  tests. Report server and pane exits independently. (#164)
- Reuse one operation slot for exact-target reads in the control tests.
  Release retained publisher handles after wire retirement. (#166)
- Trace the cold-start supervisor from its first spawn so the test can
  observe its exit reason after the process has stopped. (#168)
- Select the test and packed-example tmux executable through
  `LIBTMUX_TEST_TMUX` before falling back to `LIBTMUX_TMUX` and `PATH`,
  treating blank values as unset, and clear `LIBTMUX_SOCKET` and
  `LIBTMUX_SOCKET_PATH` in test and example child environments. (#107)
- Allow more time for packed pure examples to start a fresh Elixir VM.
  Failure output names the program, stage, deadline and child output.
  Set `LIBTMUX_PACKED_VM_TIMEOUT_MS` to adjust the deadline. (#155)

## libtmux 0.1.3 (2026-11-21)

### Fixed

- Finish the release job once Hex accepts the package and documentation.
  When approval is required, the job log links to the staged release so
  maintainers can approve it later. (#100)

## libtmux 0.1.2 (2026-11-21)

### Added

- Start a private tmux server with `LibTmux.Server.start/1` and stop it with
  `LibTmux.Server.stop/2`. The server runs in a mode-700 directory below
  `:root`, with a private `TMUX_TMPDIR`, no inherited `TMUX` or `TMUX_PANE`
  and an empty configuration by default. `start/1` returns once the socket
  answers. The process that starts it owns it: the server stops when that
  process exits, even if the VM is killed. `stop/2` removes the directory and
  keeps it when the server still answers. It refuses a Server that `new/1`
  built. (#82)
- Run a function against a private server with `LibTmux.Server.with_owned/2`,
  which starts the server, calls the function and stops the server afterward.
  A failing stop never replaces an exception the function raised. Examples
  and tests no longer need `System.cmd`, a shell preamble or a Python
  launcher to start tmux. (#85)
- Kill what a program created with `LibTmux.Server.kill/2`,
  `LibTmux.Session.kill/3`, `LibTmux.Window.kill/3` and
  `LibTmux.Pane.kill/3`, each with a bang variant. They run one-shot; a
  Control connection returns `unsupported_transport` before any I/O. (#76)

### Changed

- **Behavior change:** `t:LibTmux.Server.t/0` has a `:daemon` field, `nil`
  unless `LibTmux.Server.start/1` created the Server. Code that matches a
  Server with every field must name it. (#82)

## libtmux 0.1.1 (2026-11-01)

### Added

- Select a tmux server by name with the `:socket_name` option of
  `LibTmux.Server.new/1`, which passes `-L`. Pass it instead of `:socket`,
  never beside it. (#51)

### Changed

- **Behavior change:** `LibTmux.Server.new/1` no longer requires `:socket`.
  With neither `:socket` nor `:socket_name`, it reads `LIBTMUX_SOCKET_PATH`
  (`-S`), then `LIBTMUX_SOCKET` (`-L`), from `:env`, and passes tmux no
  socket when neither is set. tmux then follows the server `TMUX` names when
  the program runs inside tmux, and uses its default socket otherwise. A
  missing `:socket` raised `KeyError` before. An explicit `:socket` or
  `:socket_name` ignores both variables, an empty variable counts as unset,
  and an invalid one, such as a name that is `.` or `..`, raises
  `ArgumentError` that names it. A Server with no socket keeps `TMUX` and
  `TMUX_PANE` in the environment it gives tmux, for one-shot execution and
  control connections alike; a Server with a chosen socket still removes both,
  and no option of `LibTmux.Server.run/3` changes that. Leave `TMUX` out of
  `:env` to send a Server with no socket to the default socket. Control
  connections accept a Server with a socket name or no socket. (#51)

## libtmux 0.1.0 (2026-10-25)

### Added

- Create named detached sessions and windows on an existing server with
  `Server.new_session/3` and `Session.new_window/4`. These one-shot actions
  return the created ID; capture again for a bound reference. (#37)

### Changed

- `Session.windows/2`, `Session.panes/2` and `Window.panes/2` now return
  selections for filtering and checked cardinality. Use `Enum.to_list/1`
  when a list is needed. (#36)
- Number releases `0.1.N` from `0.1.0`, with no `-alpha` tag unless the
  maintainer asks for one. Any release may change or remove exported
  identifiers, and the changelog marks each break, so pin an exact version
  to avoid one.

### Fixed

- Scalar predicates returned by `LibTmux.Filter.to_predicate/2` now raise a
  coverage error for missing referenced fields before Boolean evaluation.
  (#35)

## libtmux 0.0.1-alpha.4 (2026-10-25)

### Added

- Inspect control-connection failures with `LibTmux.Control.status/1`,
  including the close reason and captured stderr. (#23)

### Changed

- Nonbang domain actions now report success only for completed commands.
  Match failures as errors; their execution evidence remains available. (#23)
- Send up to 995 literal bytes through either transport. This fixes one-shot
  input above 246 bytes and replaces the documented 1,020-byte limit. (#23)
- Capture full snapshots with fewer tmux processes. Tight byte and command
  budgets may need adjustment. (#23)

### Fixed

- Reject oversized one-shot action requests before contacting tmux and
  return validation errors callers can inspect. (#23)
- Reject inconsistent inputs to `LibTmux.Filter.to_predicate/2` when the
  filter uses relationships. Prepare against each new snapshot or use
  `LibTmux.Selection.where/2`. (#28)

### Documentation

- Follow an executable application-supervision recipe for replacement
  connections and recovery after failure. (#23)

### Development

- Retry transient HexDocs availability failures after successful package
  publication, before checking an installed consumer. (#23)
- Detect stale schema reference pages and exercise packaged supervision
  examples in CI. (#23)

## libtmux 0.0.1-alpha.3 (2026-10-24)

### Documentation

- Follow README examples for capture, filtering, window renaming and pane
  input, with explicit aliases and links to the published API reference.
  Keep fixture setup and cleanup outside the task snippets. (#14)

### Development

- Check README, filtering and API-reference examples in CI, including real
  tmux execution, packaged consumers and owned-process cleanup. Detect drift
  between displayed snippets and their executable sources. (#14)

## libtmux 0.0.1-alpha.2 (2026-10-24)

### Added

- Execute routine commands with `LibTmux.Control.execute/3` without manually
  reclaiming completed operations. `LibTmux.Control.with_connection/2` owns
  connection setup and cleanup around a callback. (#9)
- Split panes, rename sessions and windows, send text or named keys, and
  capture pane contents through domain functions. (#9)
- Build references from captured observations with
  `LibTmux.Ref.from_observation/1`. Qualified-control splits return the
  created pane ID and a bound reference for follow-up actions. (#11)
- Traverse captured session windows and panes with named helpers in
  `LibTmux.Session` and `LibTmux.Window`, without contacting tmux. (#11)

### Changed

- Capture larger servers with fewer tmux commands and query relationships
  without repeatedly validating the captured graph. Direct relationship
  lookups report ambiguity only for the requested objects. (#9)
- Choose split command intent explicitly: session defaults, an empty pane,
  shell text or an argument vector. Argument vectors keep their meaning
  when arguments are added or removed. (#11)
- Get completed values directly from domain bang actions. Unsuccessful
  outcomes raise `LibTmux.Action.CompletionError` with the original evidence;
  ordinary actions retain outcomes for inspection. (#11)
- Report invalid action inputs with their paths and accepted forms, without
  retaining rejected values in diagnostic details. (#11)

### Fixed

- Preserve `nil` when tmux reports an absent pane PID. (#11)
- Reject malformed external filter arrays within the configured limits. (#11)

### Documentation

- Follow separate guides for capture, one-shot actions, managed control and
  retained operations, with executable examples for each workflow. (#9)
- Add `examples/quickstart.exs`, a script that starts a private tmux
  server, captures it and prints its window and pane counts. (#7)
- Document `t:LibTmux.Snapshot.indexes/0` as an opaque type. The
  `t:LibTmux.Snapshot.t/0` reference now links it instead of printing the name
  as plain text. (#8)
- Handle uncertain execution and cleanup failures with a complete recovery
  example; use focused reference examples for cardinality and relationships. (#11)

### Development

- Include this changelog in the Hex package and ExDoc reference. (#9)
- Fail `scripts/check_public_contracts.exs` and `mix test` when a public type,
  spec or callback names a private type, which the generated reference cannot
  link. (#8)

## libtmux 0.0.1-alpha.1 (2026-10-21)

### Added

- Capture sessions, windows, panes, clients and linked-window membership as
  immutable snapshots. Reuse observations without further tmux commands. (#2)
- Select captured objects with `Enum`, native predicates, checked cardinality
  and relationship filters. Share portable filters through versioned JSON. (#2)
- Run Linux one-shot commands with deadlines, output limits and partial-output
  errors. Metadata reads do not attach a client or create a session. (#2)
- Open experimental control connections to existing sessions. Submit requests,
  await retained operation results and reconnect explicitly without replaying
  mutations. (#2)

### Documentation

- Add an ExDoc API reference, public type documentation and field and
  relationship guides. A complete example captures panes, selects them locally
  and reads through one-shot and control connections. (#2)

### Development

- Build the Linux I/O helper through Mix with a C11 compiler. The core has no
  third-party runtime dependencies or NIF. (#2)
- Check tmux 3.3, 3.3a, 3.4 and 3.8 in Linux CI and exercise the packed core
  outside the checkout. (#2)
- Publish the core package and ExDoc documentation to Hex from matching version
  tags after the required Linux checks pass. (#2)
