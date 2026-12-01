# Owned programs in tmux panes

The concept runs two SHA-256 workers in separate panes. The left worker
finishes while the right worker waits for a writer on a FIFO. The caller
can retain and verify the left digest, stop waiting for the right worker,
then cancel and join that worker.

Run the example from a checkout of this concept. Use Linux, the
repository's Elixir and OTP toolchain, a C11 compiler and Linux headers,
tmux 3.8, and the `sha256sum` and `mkfifo` commands. Fetch the checkout's
development dependencies with `mix deps.get`. Put tmux 3.8 on `PATH` or
set `LIBTMUX_TEST_TMUX` to its absolute path.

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

`LibTmux.Program.start/3` splits an exact pane on a private server started
with `Server.with_owned/2` or `Server.start/1` and the default empty
configuration. It checks the answering daemon's exact 3.8 release profile
and the target reference. The launcher connects to a private Unix socket in
the server's directory. The owner matches Linux peer credentials to the
exact pane launcher PID. It transfers the socket to a process that monitors
the creator and the daemon before the owner releases the child. Startup
uses one deadline across these steps. A setup error after the split keeps
the acknowledged pane ID and the failed phase. It reports an acknowledged
pane removal if the remaining budget permits one. The owned server scope
handles any pane that remains. The launcher calls `execv` with an absolute
program path and literal arguments. A start reply observes the fork. An
exec failure is reported separately from exit 127. If the fork acknowledgement
times out after release, the child may already have started. Closing the
channel requests retirement. The start error leaves that outcome unknown.

`Program.await/2` preserves separate variants for a normal status and a
terminating signal. A timed-out wait sends no cancellation.
`Program.cancel/2` requests SIGTERM through the private connection,
escalates to SIGKILL after 250 ms and waits within the caller's budget.
The launcher signals its unreaped child and reports the actual `waitpid`
outcome after reaping it and the descendants it adopts.
`cleanup: :retired` records this application-tree evidence.
Launcher exit and pane removal have separate evidence.
Cancellation can race a natural exit. A cancellation timeout can mean
the launcher is still terminating the application. Await the retained
result or retry cancellation on the same handle. The launcher also has
a 120-second lifetime and begins termination if the owner's socket closes.

Application stdin, stdout and stderr use the pane's PTY. `send_text/2`
and `send_keys/2` submit input to the live pane. The application and its
terminal settings determine interpretation. An interactive Ctrl-C can be
ignored. The private cancellation channel still works in that case.

The concept uses a silent retained pane for a separate rendered screen
observation, capped at 64 KiB with no history. Capture waits until tmux
reports that the launcher pane has died. Terminal scrolling and redrawing
can discard or replace earlier text. The result keeps the child outcome
when the screen is unavailable. Each wait reobserves the screen, while the
exit evidence stays fixed. The handle can be shared with another local
process while the creator and its daemon are alive. The creator's exit
closes the channel. Server teardown retires the retained panes.

## Qualification limits

This prototype assumes exclusive use of an owned, empty-config daemon and
trusted executables. The native fixtures exercise short-lived output, empty
and shell-significant argv, exit 143, signal 15, an exec error, literal PTY
input, wait timeout, cancellation of a worker and SIGKILL escalation. One
case reaps a resistant worker and its descendant, then completes
interactive input on a still-running sibling. The tests check process
identities and socket teardown, including creator exit with an active
application. A forced setup failure checks that the pane is removed
before the application starts. A pressure case checks that the final,
unterminated row survives after 40,000 prior lines scroll off the screen.
Separate applications must share ownership policy before using the same daemon.

Admission across handles, a run-to-completion API, lifetime options,
application environment and geometry, authoritative pane replacement
protection, and orphan recovery still need qualification. The tmux action
path inherits the one-shot check/use race.
The final-screen check covers the bounded
fixtures. Other output pressure patterns and reporting of terminal history
loss need dedicated cases. Process-tree and failure-path coverage needs
unreapable children and launcher loss. The application
has the caller's filesystem and network access.

The release check is a local profile for this concept. The general native
capability discovery proposed in
[PR #94](https://github.com/libtmux/libtmux-elixir/pull/94) and the full
owned-program contract in
[issue #89](https://github.com/libtmux/libtmux-elixir/issues/89) have
broader scope.
