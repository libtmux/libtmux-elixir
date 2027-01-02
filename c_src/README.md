# Owned I/O helper

`owned_io.c` is part of libtmux, built from source by Mix. It is a separate
native executable, with no NIF or third-party library. On Linux it uses
`prctl(PR_SET_CHILD_SUBREAPER)`, `PR_SET_PDEATHSIG`, `O_PATH`, `SO_PEERCRED`,
`pipe2`, and a mounted `/proc` for full child-tree adoption and borrowed socket
pinning. On macOS and BSD targets `owned_io.c` compiles a portable POSIX backend
using process-group isolation (`setsid`/`kill(-child, SIGKILL)`), `waitpid`,
and bounded `RLIMIT_NOFILE` fd closing; kernel subreaper adoption and
`--control-client` socket-inode pinning remain Linux-only and fail explicitly
on non-Linux hosts. The Elixir runtime (`Transport.OneShot`,
`ProcessIdentity`, `Program`) remains Linux-gated in `0.2.x`.

Before `execve` / `execv`, every spawned child calls `reset_child_signals()` to
reset `SIGCHLD`, `SIGTERM`, `SIGHUP`, `SIGINT`, `SIGQUIT`, and `SIGPIPE` to
`SIG_DFL`, then unblock signals with `sigprocmask(SIG_SETMASK, ...)` last.

The private `--exec-one PROGRAM` mode preserves singleton argv for pane splits.
Before transport initialization, it replaces itself through `execvp` with
`[PROGRAM]`, retaining tmux's environment, descriptors and cwd. It forks no
child and provides no transport ownership/cleanup protocol; tmux owns the
pane process. Exec failure exits 1, as tmux's argv path does. Other argument
shapes are rejected. tmux retains this helper path for commandless respawn,
so removing or relocating the installation can break that later operation.

For managed control, the helper opens the selected Linux socket with
`O_PATH`, connects to its pinned inode and compares `SO_PEERCRED` and
process start ticks with the qualified daemon. It then runs tmux with
`-N -S /proc/self/fd/N` and keeps that descriptor through exec. Replacing the
original pathname cannot redirect the client. Closing the client releases the
pin. A full accept queue or an unavailable peer identity fails before exec.

## Private protocol

Messages use a two-byte big-endian length. Input payloads are at most
32,768 bytes. Child output enters separate pipes and cannot write the
helper's protocol descriptor. Each stdout/stderr credit allows one response
with at most 8,192 data bytes. The fixed output queue has eight slots.

| Input | Payload after type |
|---|---|
| `O` | Version `3`, stdin-open byte, timeout milliseconds (u32), cwd string, argv count (u16) and strings, environment count (u16) and `key=value` strings |
| `R` | Stream byte (`1` stdout, `2` stderr), credit bytes (u16) |
| `W` | Request ID (u32), one nonempty bounded write |
| `C` | Close child stdin after the acknowledged write |
| `Q` | Stop and retire the owned tree |
| `T` | Acknowledge terminal `E` or `F` kind 1–3; send no further input |

Strings use a u16 byte length and reject NUL. The whole initialization
payload has a 32 KiB ceiling. Argv permits 2,048 entries including the
executable; environment remains limited to 256 entries. Target values pass
directly to child `execve`; empty and arbitrary non-NUL values remain bytes. They do
not configure the helper's startup.

| Output | Meaning |
|---|---|
| `S` + pid (u32) | Exec pipe closed successfully; diagnostic PID without a live-PID reservation |
| `D` + stream + bytes | One credited chunk |
| `Z` + stream | Credited stream EOF |
| `A` + request ID + delivered bytes (u16) + failed byte | Child-pipe write outcome; not command completion |
| `C` | Child stdin closed |
| `E` + reason + exit status (u32) | Owned children reaped; reason `0` natural, `1` stop, `2` timeout, `3` failure |
| `F` + kind + errno (u32) | Kind `1` protocol/setup, `2` exec, `3` I/O; kind `4` reports incomplete cleanup |

`E` and `F` kinds 1–3 follow child retirement. Kind 4 does not prove
retirement and must not be acknowledged. After terminal proof the helper
discards earlier credits, writes and stops, keeping its input open until
`T` arrives. The owner then sends no further input and waits for the actual
helper exit. This prevents a late cancellation from racing helper exit and
destroying the Port's exit-status evidence. No output frame follows terminal
proof. Exit 124 reports missing terminal delivery or acknowledgement after
the existing 750 ms delivery allowance. A helper exit alone is not a
successful command result.

A zero or oversized length is a fatal protocol error. The helper discards
that invalid two-byte header and resets to a fresh header so the owner can
acknowledge terminal proof. It does not recover the rejected payload or
resume child I/O. Further malformed data cannot extend the delivery deadline.

## Ownership limits

The parent pipe remains observed while output or child input is blocked.
Parent EOF and handled termination signals initiate cleanup. The helper
signals its process group before reaping the leader, then kills and reaps
adopted direct children. This helper is their sole reaper, preventing
numeric child PID reuse during signalling.

Cleanup and terminal delivery use 750 ms allowances. An uninterruptible
child can remain owned beyond that allowance; the helper reports incomplete
cleanup and retains ownership until it can reap. Helper SIGKILL, hostile
indefinite forks and host compromise have no unconditional cleanup promise.
Server-owned tmux jobs are outside a borrowed client's ancestry. Tmux
clients need `-N`. `LibTmux.Server.start/1` is the separate lifecycle for a
server the program creates: it runs a foreground `tmux -D` as the persistent
owned child.

## Pane program concept

In `--program-pane PATH CWD EXECUTABLE [ARG ...]` mode, the helper is the
tmux pane process. An empty directory keeps the inherited working directory.
The absolute executable is already validated by the caller. The launcher
connects to a private stream socket that carries bounded records. Each is
ASCII except the environment block after `G`.

- `R PID\n` reports the launcher PID. The owner compares the PID with
  Linux `SO_PEERCRED` credentials and the accepted pane before sending `G`.
- `G` releases the launcher. One count byte, a two-byte big-endian length
  and that many bytes of `NAME=VALUE` entries follow, each ended by a NUL.
  The launcher accepts up to 16 entries in 18,464 bytes and waits 5 seconds
  for the whole record. The environment overrides travel here, so no value
  is in the launcher's arguments or in tmux's `#{pane_start_command}`.
- `S PID\n` reports the forked child once it leads the terminal's foreground
  process group, so a key typed after it reaches the program. A close-on-exec
  pipe distinguishes an exec failure from the program's own exit.
- The owner closes its side for writing to cancel the program. A closed
  connection also requests retirement.
- `E STATUS\n`, `K SIGNAL\n` or `X ERRNO\n` reports a normal exit, a
  terminating signal or launch failure.
- `J\n` proves tree retirement after supervisor loss. The application
  wait status is unknown. `U\n` leaves cleanup unproved.

The launcher exits 0 after it has reported the result and 122 after a failure.
It exits 121 when the pane is no longer the program's: a respawn without a
command ran the launcher again and its socket is gone, or its terminal hung
up. The owner reads that status from tmux.

The program has its own process group, as the process of a plain pane does, so
a signal to that group spares the launcher and the subreaper. The subreaper
moves to its own session. That leaves the program's group orphaned, as in a
plain pane, so the suspend key does not stop it. The subreaper resumes a
program that another signal stopped, as tmux does for a pane's process.

The launcher retains the PTY while a separate subreaper watches the
control socket, the parent pipe and terminal hangup. After retirement,
the subreaper sends the actual child result. It also retires the adopted
tree after a launcher exit. A surviving launcher can reap the tree after
supervisor loss. The socket carries these records and no program output.
The owner observes the retained rendering separately. The
[concept guide](../docs/owned-program-concept.md) describes the tested profile
and qualification gaps.
