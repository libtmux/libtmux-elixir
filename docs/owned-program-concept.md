# Owned programs in tmux panes

Use `Program.run/4` when the caller owns the application's lifetime. Run
this example from the checkout on Linux with `printf` and a
[known release](capabilities.md#known-releases) from tmux 3.8 (`3.8`, `3.8a`
or `3.8b`) installed. Unlisted releases, including newer ones, return
`unsupported_version`.

```console
$ mix run examples/run_application.exs
```

The example checks the application's exit status and confirms the pane was
removed. It reads the screen and requires no text on it, because the
[end of the output can be missing](#application-evidence).
[Complete program](../examples/run_application.exs)

<!-- example: examples/run_application.exs#run -->

```elixir
{:ok, _report} = Program.capabilities(server, target)
argv = ["/usr/bin/printf", "application complete\n"]

{:ok, %{exit: {:status, 0}, screen: screen, pane_cleanup: :removed}} =
  Program.run(server, target, argv)

# The exit is exact. printf exits right after writing, so the screen
# can lack the end of its output; the example requires no text on it.
true = is_binary(screen)
IO.puts("exit=0 pane=removed")
```

<!-- /example -->

## Send terminal input to an application

```console
$ mix run examples/interact_with_application.exs
```

The byte counter consumes four literal bytes and a newline through its PTY.
The example sends EOF on a fresh line and verifies the result before closing
the accepted pane. [Complete program](../examples/interact_with_application.exs)

<!-- example: examples/interact_with_application.exs#input -->

```elixir
{:ok, _report} = Program.capabilities(server, target)
{:ok, application} = Program.start(server, target, ["/usr/bin/wc", "-c"])

:ok = Program.send_text(application, "pine")
:ok = Program.send_keys(application, ["Enter", "C-d"])

{:ok, %{exit: {:status, 0}, screen: screen}} =
  Program.await(application, 3_000)

true = "5" in String.split(screen, "\n", trim: true)
{:ok, %{pane_cleanup: :removed}} = Program.close(application, 3_000)
IO.puts("exit=0 input_bytes=5 pane=removed")
```

<!-- /example -->

## Wait for and cancel independent workers

The concept runs two SHA-256 workers in separate panes. The left worker
finishes while the right worker waits for a writer on a FIFO. The caller
can retain and verify the left digest, stop waiting for the right worker,
then cancel and join that worker.

Run the example from a checkout of this concept. Use Linux, the
repository's Elixir and OTP toolchain, a C11 compiler and Linux headers,
tmux 3.8 or a newer known release on `PATH`, and the `sha256sum` and `mkfifo`
commands. Fetch the checkout's development dependencies with `mix deps.get`.

```console
$ mix run examples/compare_program_files.exs
```

The left line includes `exit=0` and a verified SHA-256 digest. The right
line reports `signal=15 cleanup=retired`. The program checks the left
result again after cancellation and verifies the owned socket was removed.
The complete example is in
[compare_program_files.exs](../examples/compare_program_files.exs).

<!-- example: examples/compare_program_files.exs#workers -->

```elixir
{:ok, _report} = Program.capabilities(server, target)
{:ok, right} = Program.start(server, target, [hash, "--", right_path])
{:ok, left} = Program.start(server, target, [hash, "--", left_path])

{:ok, %{exit: {:status, 0}, screen: screen}} = Program.await(left, 3_000)
digest = Base.encode16(:crypto.hash(:sha256, input), case: :lower)
true = String.contains?(screen, digest)
IO.puts("left exit=0 sha256=#{digest}")

{:error, %{kind: :program_timeout}} = Program.await(right, 50)

{:ok, %{exit: {:signal, 15}, cleanup: :retired}} =
  Program.cancel(right, 3_000)

IO.puts("right signal=15 cleanup=retired")
{:ok, %{exit: {:status, 0}, screen: ^screen}} = Program.await(left, 3_000)
```

<!-- /example -->

## Application evidence

`LibTmux.Program.start/4` splits an exact pane on a private server started
with `Server.with_owned/2` or `Server.start/1` and the default empty
configuration. `Program.capabilities/3` checks that the answering daemon
runs a [known release](capabilities.md#known-releases) from tmux 3.8 (`3.8`,
`3.8a` or `3.8b`), then its named requirements, advertised command names and
target reference, before creating a socket or splitting. Unlisted releases,
including newer ones, return `unsupported_version`.

Each start reserves one of 16 supervised slots for the application.
The slot covers startup, the running application and its retained pane.
Closing the program frees the slot, and so does the exit of the process
that started it. Recoverable startup handles keep the slot until they are
closed.
Admission at capacity returns `:program_capacity` before creating a
listener or submitting a split. An expired admission cannot start after
the supervisor resumes.

### Startup and launcher

The startup task owns a private Unix listener in the server directory. It
monitors the creator and daemon while a separate worker submits the split.
The launcher connects to that listener. The owner verifies Unix peer
credentials before releasing the application. The listener closes as soon as
it has accepted the launcher. Losing the creator closes and unlinks the
listener even when startup has no pane receipt.
When startup has acknowledged the split, the task attempts bounded removal
of that generation. Without the receipt, the exact pane is unknown.
Startup shares one deadline across those steps. After an acknowledged
split, a failed setup gets a separate pane-removal budget. The error keeps
its original cause, the pane ID and removal evidence. If removal remains
unproved, pass the error's startup handle to `Program.close/2` to retry it.
That retry reports pane removal separately from the unavailable application
outcome.

The pane launcher uses the native helper selected by the owned server.
The worker receives an absolute executable, literal argv, an optional
absolute working directory and up to 16 environment overrides. The
overrides travel on the private connection. The launcher's command line
and tmux's `#{pane_start_command}` hold the executable and its argv but
no override. The controlling terminal remains the new pane. The caller
can choose split axis and size. Startup observes the fork. A failed exec
or directory change reports an errno independently from the application's
own exit. Expiry after release can leave startup and cleanup unknown.

The program leads the terminal's foreground process group, as the process of
any tmux pane does. A signal to its own group does not reach the launcher, a
shell has job control, a command under `timeout` can read the terminal and
`#{pane_current_command}` names the program. If the program is stopped, the
supervisor resumes it, as tmux does. `setsid` forks when it leads a group and
then ends at once, so use `setsid --wait`.

### Waiting, cancellation and close

`Program.await/2` preserves separate variants for a normal status and a
terminating signal. Concurrent callers can wait on the same retained result
with independent deadlines. Each caller uses its remaining budget for the
final screen capture. A timed-out wait sends no cancellation.
`Program.cancel/2` requests SIGTERM through the private connection,
escalates to SIGKILL after 250 ms and waits within the caller's budget.
The supervisor signals its unreaped child and reports the actual `waitpid`
outcome after reaping it and the descendants it adopts. It also retires that
tree if the owner socket, launcher or pane PTY closes.
After supervisor loss, a surviving launcher can prove tree retirement
without an application status. `Program.close/2` can remove that pane
while preserving the missing-status error.
`cleanup: :retired` records this application-tree evidence.
If the launcher is lost as well, the error names a `reason` instead. Closing
still removes the pane and frees the slot, but processes that the program
started can then outlive it.
Launcher exit and pane removal have separate evidence.
Cancellation can race a natural exit. A cancellation timeout can mean
the launcher is still terminating the application. Await the retained
result or retry cancellation on the same handle. The worker has a
120-second native lifetime. A caller can choose a shorter owning wait.

`Program.run/4` waits under its operation deadline, then uses a separate
cleanup budget. It returns the application outcome and pane removal
evidence. If it times out, it keeps the wait failure and includes the cleanup
result. Incomplete cleanup retains the accepted handle. `Program.close/2`
joins an accepted handle and removes that generation's pane.
If slot retirement times out after pane removal, the error still includes
the confirmed removal and any application outcome.

### Pane ownership and replacement

Application stdin, stdout and stderr use the pane's PTY. `send_text/2`
and `send_keys/2` submit input to the accepted live pane. Startup marks the
pane and records its terminal and its start command. The mark counts only
while tmux shows both unchanged. Input, capture and removal check it in the
same tmux queue as the action, with nothing between the check and the
action. A replacement keeps its own screen and process. The program and
its terminal settings determine how input is interpreted.

Another client can respawn the pane with `respawn-pane -k` or empty it
with `respawn-pane -k -E`. The launcher ignores the hangup but sees the
lost terminal. It ends the program with SIGTERM, then SIGKILL after
250 ms, so a program that ignores the hangup does not run on unnoticed.
`Program.await/2` returns how the program ended, with an error in place of
the screen. `Program.close/2` and `Program.run/4` return
`:program_pane_unavailable` with that result and `pane_cleanup: :replaced`,
leave the new pane alone and free the slot.

Two replacements can leave the terminal and the start command as they were.
The pane's exit status tells them apart:

- A respawn without a command runs the launcher again. It finds its socket
  gone and exits 121. If the pane is emptied before that, it shows status 1 or
  signal 1. A launcher leaves none of these in the program's own pane.
- A pane emptied on tmux 3.8 has no exit status if the program had ended.
  Otherwise it gets the 121 of a launcher that lost its terminal.

A native `pane-created` hook on the pane also clears the mark. It takes the
place of a global `pane-created` hook of yours on that pane. tmux runs it
late while an event hook of yours waits, and never for a respawn that an
event hook makes. Only then, and only on tmux 3.8, one replacement still
passes for the program's pane: a pane emptied in the instant between the
launcher's exit and tmux recording it. The screen is then the replacement's
and closing removes it. The exit is always the program's own.

Closing frees the slot when tmux shows that the pane is gone or is no longer
the program's, or when the tmux server itself has ended. After a failed or
cut reply, or a deadline, the program keeps its slot and the error keeps the
handle. Close it again to retry. A startup handle cannot show that its pane
was replaced, because the pane may never have had the mark. The slot then
stays taken until the process that started the program exits.

tmux marks a pane dead only after the command of a `pipe-pane` of yours has
taken all its output. `await/2`, `run/4` and `close/2` wait for that within
their deadline, so closing does not cut your log. After the deadline,
`await/2` returns the exit with an error in place of the screen. `run/4` and
`close/2` return an error with the exit and the handle, and the pane stays.
Close it again once the command has caught up.

### Screen capture

The implementation uses a silent retained pane for a separate rendered screen
observation, capped at 64 KiB. `Program.screen/2` captures the current
rendering. `Program.await/2` waits for tmux to mark the pane dead before
capturing. Both return retained and discarded history-row counts separately
from the visible bytes. These counts describe tmux's history grid. Terminal
redraw can replace text without adding a history row. The result keeps the
child outcome when screen capture fails. Losing the creator or private
completion owner triggers guarded pane cleanup. The scoped server teardown
clears panes left after an unproved cleanup attempt.

The screen is text: one line per visible row, wrapped rows joined, no
escape sequences, and U+FFFD for bytes that are not UTF-8. A screen above
the cap is an error in the result, never a shortened screen.

The end of a program's output can be missing from the screen when the
program exits right after writing it. The exit status and the signal stay
exact. On tmux 3.8 on one Linux machine, the last line of `seq 1 5000` was
missing from the screen in 2 of 300 runs, and a `printf` of under ten
bytes was missing in none of 300. A program whose last output matters
should stay, for example reading its terminal, until
`Pane.wait_for_text/4` has seen it.

## Screen encoding and VT fidelity

`Program.screen/2` and `Program.await/2` run `capture-pane -p -J -S 0 -E -`
on the owned pane and return raw bytes. Behavior below was verified against
tmux 3.8 (`cmd-capture-pane.c`, `grid.c` and `input.c` at tag `3.8`).

| Input or feature | Captured `:screen` | tmux 3.8 source |
| --- | --- | --- |
| SGR / CSI escape sequences | Stripped (`-e` is not passed) | [`cmd-capture-pane.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/cmd-capture-pane.c#L335-L342) |
| OSC titles, OSC 8 hyperlinks, DCS | Consumed by parser; omitted | [`cmd-capture-pane.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/cmd-capture-pane.c#L335-L356) |
| Invalid UTF-8 (`0xFF`, truncated lead byte) | Replaced with U+FFFD (`EF BF BD`) | [`input.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/input.c#L783-L793) |
| Wide CJK glyphs | Emitted once as UTF-8 (`GRID_FLAG_PADDING` skipped) | [`grid.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/grid.c#L1214-L1215) |
| Combining marks (e.g. `e` + U+0301) | Preserved with the base character in UTF-8 | [`grid.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/grid.c#L1228-L1230) |
| Bare CR (`\r`) | Cursor returns to column 0; later writes overwrite in place | [`input.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/input.c#L1369-L1371) |
| Tabs (`\t`) | Literal `\t` over empty/default spaces within cell limit; otherwise cursor advance | [`input.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/input.c#L1331-L1361) |
| Wrapped lines and trailing spaces | `-J` joins wrapped rows, omits unwritten cells past `cellused`, keeps written trailing spaces | [`cmd-capture-pane.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/cmd-capture-pane.c#L339-L404) |
| Row endings | `\n` after each non-wrapped visible row, including the last | [`cmd-capture-pane.c`](https://github.com/tmux/tmux/blob/7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53/cmd-capture-pane.c#L403-L404) |
| Bytes above 65,536 | `{:error, %LibTmux.Error{kind: :resource_limit, phase: :capture}}`; never truncated | `lib/libtmux/program/pane.ex` |

`argv` and `:cwd` accept any NUL-free bytes (including newlines and invalid
UTF-8) up to the client-message cap below.

## Limits

| Limit | Value | Past it |
| --- | --- | --- |
| Programs starting, running or retained, per application | 16 | `program_capacity`, before a listener or a split |
| argv | 59 entries, no NUL, and a split command within one 16,364-byte tmux client message: about 3,800 bytes of argv and `:cwd` | `invalid_program_argv` |
| Environment overrides | 16, a name of 128 bytes, a value of 1,024 | `invalid_program_environment` |
| `start/4` startup, and the whole `run/4` call | 5,000 ms by default | `program_timeout` while the program runs, `timeout` from a tmux command |
| Pane removal after a failed start, and `run/4` cleanup | 2,000 ms by default | the error keeps the handle |
| Cancellation | SIGTERM, then SIGKILL after 250 ms | |
| Program lifetime | 120 seconds from its start | SIGTERM, then SIGKILL; the result is `{:signal, 15}` or `{:signal, 9}` |
| Screen | 65,536 bytes | an error in place of the screen; the exit is kept |

## Error kinds

All failures return `%LibTmux.Error{kind: kind, phase: phase, details: details}`.
`LibTmux.Program` emits these kinds directly (in addition to `LibTmux.Server`
discovery errors such as `unsupported_version`):

| `kind` | When it happens | Recovery details |
| --- | --- | --- |
| `unsupported_program_profile` | Known daemon release below 3.8 | `claims`, `observed`, `required`, `remedy` |
| `unsupported_version` | Daemon release not in `priv/tmux/capabilities.json` (including newer than `3.8b`) | `observed`, `minimum` |
| `invalid_argument` | Timeout outside `1..600_000` | none |
| `invalid_program_target` | Target ref is not a pane | none |
| `invalid_program_options` | Unknown, duplicate or invalid option | none |
| `invalid_program_argv` | Empty, relative, NUL-containing, >59 entries, >16,000 raw bytes, or split exceeds 16,364 bytes | `reason` |
| `invalid_program_directory` | `:cwd` is relative, contains NUL, or >16,000 bytes | none |
| `invalid_program_environment` | >16 entries, bad name, NUL, or value >1,024 bytes | none |
| `not_owned` | Server descriptor has no owned socket or daemon | none |
| `program_capacity` | 16 slots already active or retained | `limit: 16` |
| `program_owner_unavailable` | Supervisor or owner exited during start | none |
| `program_channel` | Private Unix socket listen, accept or read failed | `reason` |
| `program_launcher_unproved` | Launcher PID or `SO_PEERCRED` mismatch | none |
| `program_launch_failed` | `chdir`, `setenv` or `execv` failed in the child | `errno` |
| `program_timeout` | Caller deadline expired during start, run, await, cancel or owner retirement | `handle` (and `cleanup` or `pane_cleanup` when applicable) |
| `timeout` | One-shot tmux command deadline expired | `handle` when a pane may remain |
| `command_error` | tmux refused a command (including a refused split beside a `command-error` hook; `:stdout` is dropped) | `exit_status`, `stderr`, `code` |
| `invalid_reply` | Missing or malformed receipt from tmux | `handle` when pane state is unproved |
| `stale_server` | Daemon PID or start time changed or exited | none |
| `program_pane_unavailable` | Pane gone or replaced/emptied by another client | `pane_cleanup: :replaced` and `application` on close/run when proved |
| `program_screen_unavailable` | `capture-pane` output missed its receipt | none (exit is kept in `await/2`) |
| `resource_limit` | Screen exceeded 65,536 bytes | none (exit is kept in `await/2`, `history: :unavailable`) |
| `program_finished` | Input sent after the program exited | none |
| `program_result_unproved` | Launcher/supervisor lost, or handle already closed | `cleanup: :retired` or `reason`, plus `pane_cleanup` |

## Qualification limits

This runtime is Linux-only; there is no Windows or ConPTY support.
`c_src/owned_io.c` builds a portable POSIX backend on macOS and BSD under
`_POSIX_C_SOURCE 200809L` using `setenv`, without subreaper adoption or
borrowed-socket pinning.

This implementation assumes exclusive use of an owned, empty-config daemon and
trusted executables. Keep the reserved pane-local hook and option intact
and native commands unaliased. The independent one-shot connection still
depends on the owned daemon directory. The same-queue guard covers pane
replacement within that daemon.

The native fixtures exercise exit 143, signal 15, SIGKILL escalation,
exec failure, terminal input, premature owner exit and launcher loss.
They verify isolation from a surviving sibling. A replacement injected
at dispatch receives no input from the old handle. The pressure fixture
retains an unterminated final row after 125,000 output rows.

The fixtures cover loss of the creator before split, after the split
receipt and during a run. Arbitrary concurrent tmux clients, cancellation
at every setup phase and simultaneous loss of both native owners remain
outside this qualification. Descendant retirement depends on a surviving
subreaper and Linux process state.
The application has the caller's filesystem and network access.

Program checks the [connected daemon's capabilities](capabilities.md) and
requires a known release from tmux 3.8 (`3.8`, `3.8a` or `3.8b`). For a lookup
against upstream source, use the
[release map](api-examples.md#choose-a-native-release).
