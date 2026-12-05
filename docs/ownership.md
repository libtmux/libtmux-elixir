# Execution ownership

`LibTmux.Transport.OneShot.run/3` runs an absolute executable and argv on
Linux without a shell. It returns bytes, process exit status and cleanup
evidence separately. A nonzero process exit is still a completed transport
result; the tmux command layer interprets that status. Public domain actions
and persistent control use these ownership boundaries. Start with
[one-shot actions](one-shot-actions.md) or [managed control](managed-control.md);
this guide explains the lower-level contracts.

The native helper supplies receive credits that an ordinary OTP Port
lacks. It reads each stdout/stderr pipe only against one bounded credit;
its control pipe stays responsive while output or stdin is blocked. A
capture limit after delivery cannot bound an upstream mailbox while its
owner is descheduled.

## Limits and results

Default ceilings are 1 MiB stdout, 64 KiB stderr and 4096 retained chunks.
Byte limits may be 0–16 MiB per stream; chunk limits may be 1–65,536.
`max_total_bytes` limits both streams together to 0–32 MiB; its default is
the sum of the stream limits. The retained prefix obeys both ceilings.
Encoded cwd, argv and environment together fit a 32 KiB initialization
payload. Argv has at most 2,048 entries including its executable; environment
has at most 256 entries. Target environment values preserve empty strings and
non-NUL bytes; inherited tmux context is removed. Requested variables apply
to child `execve`; the helper inherits the trusted host environment.

The timeout defaults to 5000 ms and is at most 600,000 ms. A caller can
pass an existing `LibTmux.Deadline` instead. Admission, startup and capture
share that budget. Cleanup has a separate allowance up to 750 ms. Expiry
never turns partial output into success.

Overload stops the owned producer and returns a structured error with a
bounded prefix. `cleanup: :retired` requires private child-retirement evidence
and helper exit. Missing proof stays `:unknown`. An exit status or retryable
error never authorizes replay.

The worker acknowledges terminal child-retirement proof before the helper
exits. The helper keeps its input open while earlier cancellation or read
credits drain; after acknowledgement the worker writes nothing further.
This preserves the helper's separate exit-status evidence. Missing
acknowledgement uses the existing 750 ms delivery allowance.

The worker monitors its caller. Caller death initiates cleanup; worker/VM
death closes the helper's parent pipe. Caller settlement and retirement
remain separate. Closing the reply alias also removes an already-delivered
result, releasing captured bytes from the caller's mailbox.

## Accounting and scope

Per-call bounds cover output bytes, chunk metadata, encoded input and
private frames. Captured chunks can coexist with an assembled result;
account for both copies. The helper has fixed input, queue and write
buffers and bounded initialization allocations. It requests 8 KiB child
pipes and a 4 KiB signal pipe. Kernel page rounding can increase the actual
capacities; a resize failure rejects startup. Parent pipes and Port delivery add
buffers outside the capture byte count. Aggregate accounting must measure
actual pipe capacities. See [the protocol](../c_src/README.md).

This primitive has one request per worker and no shared request queue.
Applications creating many independent callers need admission limits at
their host/server boundary. A per-call ceiling is not a global memory
ceiling. Ordinary finite descendants are killed and reaped. Uninterruptible
tasks, helper SIGKILL, hostile escape and host compromise are outside that
guarantee; incomplete cleanup retains uncertainty and ownership.

Use `-N` for borrowed tmux servers, and choose their socket on purpose: a
descriptor with no socket reaches the server `TMUX` names, or tmux's default
one outside tmux. Retiring a client
must not stop a borrowed server. `LibTmux.Server.start/1` is the separate
lifecycle for a server the program creates: it holds a foreground `tmux -D`
under the helper's persistent mode, so the helper retires the server when its
owner or the VM dies. Server-owned jobs still need their own ownership
boundaries.

On pristine tmux 3.3 and 3.3a, a control client that disconnects during
startup can cause a borrowed daemon to exit, taking its sessions with
it. tmux 3.7 is the first tagged release with the guard for partially
initialized control clients. For older releases, supply the SHA-256 of a build with the backport when
qualifying a borrowed server. The library matches it against the running
daemon executable in procfs. A socket replacement must pass the peer PID
and process start-tick checks before a control client can attach.
[Borrowed server setup](managed-control.md#borrowed-servers)
[Upstream change](https://github.com/tmux/tmux/commit/31c93c483afa4f94ef2091c8d9f25db4731d0e7f)

## Building and distribution

Mix builds the shipped C source with a C11 compiler and Linux headers.
`CC` may name one compiler executable. Dependency compilation generates
the executable in the application's build `ebin` directory, which a Mix
release copies with its mode intact. An external writable `MIX_BUILD_PATH`
allows the source to stay read-only. Hex archives ship the source.

Packed-core checks must compile and execute outside the checkout.
The [CLI shipping guide](ship-a-cli.md) also checks a Mix release and
a plain escript built with the published libtmux 0.1.3 package.

### Deploy an escript with its helper

On Linux, build on a system compatible with the target architecture and C
library. The target needs Erlang's `escript` command and tmux on `PATH`.
In a Mix project named `escript_pane`, use the libtmux source as a path
dependency and set `escript: [main_module: EscriptPane]` in `project/0`.
Save the program as `lib/escript_pane.ex`.

<!-- example: examples/escript_pane.exs -->

```elixir
defmodule EscriptPane do
  @moduledoc "Prints the pane ID from a private tmux server."

  alias LibTmux.{Selection, Server, Snapshot}

  @doc "Runs the smoke test with the helper deployed beside the escript."
  def main([]) do
    directory = :escript.script_name() |> Path.expand() |> Path.dirname()
    tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
    helper = Path.join(directory, "libtmux_io")
    options = [executable: tmux, native_helper: helper]

    pane =
      Server.with_owned(options, fn server ->
        Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
        server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      end)

    IO.puts(pane.id)
  end
end
```

<!-- /example -->

Build the escript and put the two files together in a trusted directory.

```console
$ MIX_ENV=prod mix escript.build
```

```console
$ mkdir -m 700 delivery
```

```console
$ install -m 755 escript_pane delivery/escript_pane
```

```console
$ MIX_ENV=prod mix run --no-start \
    -e 'File.cp!(LibTmux.Transport.Native.executable(), "delivery/libtmux_io")'
```

```console
$ chmod 755 delivery/libtmux_io
```

Move the directory away from the project, then run this command from
inside it. It prints `%0` after stopping its private server.

```console
$ ./escript_pane
```

Pass the absolute sidecar path as `:native_helper` to `Server.start/1`
for a private server or to `Server.new/1` for an existing server. Keep
the helper from the same libtmux build at that path while tmux can
respawn panes with a singleton-argv command.

### Deploy a single-file escript

Use a single file when the CLI owns the server and finishes native work
before it exits. In the same Mix project, set `main_module` to
`EmbeddedEscriptPane` and save this program as `lib/embedded_escript_pane.ex`.
It reads the compiled helper at build time, so the escript carries the
bytes for the target system.

<!-- example: examples/embedded_escript_pane.exs -->

```elixir
defmodule EmbeddedEscriptPane do
  @moduledoc "Prints a private pane ID using the helper built into the escript."

  alias LibTmux.{Selection, Server, Snapshot}
  alias LibTmux.Transport.Native

  @helper_path Native.executable()
  @external_resource @helper_path
  @helper File.read!(@helper_path)

  @doc "Runs the server with an embedded helper in its private directory."
  def main([]) do
    tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
    options = [executable: tmux, native_helper: {:embedded, @helper}]

    pane =
      Server.with_owned(options, fn server ->
        Server.new_session!(server, "demo", command: {:argv, ["/bin/cat"]})
        server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
      end)

    IO.puts(pane.id)
  end
end
```

<!-- /example -->

Build with `MIX_ENV=prod mix escript.build` and copy `escript_pane` to
the destination. Run it from any working directory. The target needs
`escript` and tmux on `PATH`. Set `TMPDIR` to a trusted writable directory
on a filesystem that allows execution if the default does not meet
those conditions. The deployed file and its directory can be read-only.

`Server.start/1` writes the embedded helper in the private server directory
with mode 0700. Commands and control clients on that descriptor use its
helper. After the server retires, libtmux removes its directory and helper.
An uncertain retirement or abrupt VM exit can leave the directory behind.
A successful run prints `%0` after teardown.

## Persistent connection components

The internal Guardian owns one native helper and monitors its Manager and
router independently. Startup grants one stdout credit after router demand.
After activation it keeps one native read in flight and buffers at most
64 KiB or 128 stdout chunks while Router consumes its previous chunk. Each
native read and delivered chunk fits 8 KiB. Exceeding either queue ceiling
closes the epoch with `resource_limit`; it does not indefinitely stop reading
from a still-attached client. These limits do not cap the borrowed tmux
server's allocations or total process memory.

Guardian caps stderr at 8 KiB and 64 chunks, and acknowledges one write
fragment at a time. A fragment fits 8 KiB; a complete rendered command fits
64 KiB. The writer rechecks the consumed publication lease, original deadline
and epoch. A partial line keeps its writer until the newline is acknowledged
or the epoch closes. Completed slots retain their generation to reject replay.

After orderly EOF or native exit, Guardian blocks further writes and drains
already-received stdout through the existing Router credits. An end token
follows pending native write acknowledgements; Router acknowledges it after
processing earlier data and write messages. Only then does ordinary closure
finalize remaining operations. Explicit closure, owner loss or protocol failure
can abort that drain. Established results survive; unfinished effects remain
uncertain. Drain and closure share the original 750 ms Guardian and 800 ms
Manager cleanup allowances. Neither clock restarts after data delivery.
Helper terminal acknowledgement remains independent of Router progress.

Deadline accounting uses one 25 ms timer, rescheduled only after consumption.
Busy delivery closes the epoch instead of suspending the owner or retrying.
Retirement needs native terminal proof, its acknowledgement and actual helper
exit; missing proof or Manager loss leaves the shared lifetime unclean.
Supervisor shutdown without those proofs also leaves it unclean.

Reserved closure revokes the exact lifetime generation without consuming a
command or metadata slot. Guardian observes that word on its accounting
timer even when Manager or Router makes no progress. A concurrent
starting-to-ready transition cannot escape revocation; retries follow only
the same generation. Revocation requests closure and blocks later checks.
It does not prove cleanup or prevent a write that already passed its final
check. Native and actor retirement remain separate required evidence.

Startup uses `attach-session -E` to preserve the borrowed session environment.
Attachment still changes client counts and session activity. After reading
the server PID and Linux process identity, a fresh same-connection challenge
must return the exact nonce/PID and receive a complete native write
acknowledgement before activation. It shares the original startup deadline.
The server and inspected `/proc` must share a PID namespace.

This requires host authority for completed, clean configuration throughout
the epoch: no aliases overriding admitted command names, no executable
effective hooks, and no unqualified messages or subscriptions that can write
to the control stream. Other clients can inject multiline text through
client-directed messages; parser limits cannot authenticate such output.
Absence of a configuration-error notification cannot certify configuration.
The library never silently disables hooks or changes configuration.

The internal epoch router registers operation identity and FIFO position
before sending fragments. A qualified reply after final-fragment dispatch
can establish an immutable logical result before the native acknowledgement
arrives. The writer still waits for native acknowledgement before advancing;
wire retirement also requires it. Completed reply events survive a later
parser error in the same chunk. Expired unsent work removes its exact queued
token before capacity reuse.

The lane admits encoded field reads, literal server user-option writes, split,
rename and literal/named input. Option names are bounded ASCII and values do
not expand. It rejects arbitrary command lines and screen capture output.
Host qualification includes pane-mode key bindings, which can enqueue other
commands in response to input.
Reply numbers must increase when observed; gaps are normal because other
clients and callbacks use the same server counter. This does not detect
every possible counter wrap or authenticate an unqualified stream.

Metadata requests use a separate fixed ETS inbox before any wake message.
Its context binds the real table owner, capacity, allowed request kinds and
atomics references. Publication creates the caller's reply alias and token;
only a small ready notification enters its mailbox. Owner completion and
caller receipt remain separate: a finished row stays occupied until alias
closure and receipt acknowledgement, or caller death. A monotone receipt
word cannot regress when a delayed old close meets a replacement generation.
Wake hints coalesce across slot reuse. Router stores the exact retired record
before notifying the waiter Inbox through that same Inbox's single pending
wake. Manager consumes the hint before examining the records. Accounting
sweeps can service records and both Inboxes while a paused publisher still
owns a pending hint.

Inbox outcomes copy every binary leaf, including map keys. Copying charges
bytes and nodes before allocation, caps depth at 64 and nodes at 8192, and
rejects functions, ports and unqualified references. Known context references
come from explicitly identified, separately bounded resources. Metadata keeps
the default 64 KiB outcome allowance; an independently configured Inbox may
reserve 1–128 KiB so a 64 KiB reply plus its envelope fits. The 1 KiB minimum
covers fixed fallback errors. Copying shares the original deadline, checked
again before result publication.

The selected waiter design retains bounded outcome copies in receipt-controlled
Inbox rows, superseding the earlier record-reference-only proposal. This avoids
cross-table pin/reclamation races at the cost of separately charged copies.
The internal waiter owner settles accepted requests from the exact immutable
terminal record before releasing it. A prior pending read cannot justify
forgetting a later completed record. Closed or expired waiters affect no
operation state; pre-acceptance await failures retain unknown effect certainty.
Manager services its separate waiter Inbox before reconnect admission and
startup continuations, and again after actor events. Both explicit forget
and automatic record expiry use the exact-record release barrier. A finished
waiter copy survives record reclamation and epoch replacement until receipt.
Lost waiter storage closes an active epoch and blocks this Manager's reuse.
If native retirement was already proved, that lifetime remains retired;
the Manager's fault does not erase cleanup knowledge or preserve lost tables
across its replacement.

### Connection accounting

Operation, metadata and waiter capacities are independent. Each defaults
to 32 and accepts 1–256 slots. Retained operations can occupy their slots
across reconnect while the same Manager survives.

| Storage | Per-connection accounting |
| --- | --- |
| Operation admission and records | One lease and one record per operation slot. Charge up to 20,000 bytes for a published request and 64 KiB for its rendered command. Charge the reply observation and logical result separately, each up to 64 KiB of line content with at most 1,024 lines. The sites can share binary backing storage. |
| Router and Guardian | At most one Router entry and one Guardian write registration per operation slot, one active writer and one bounded parser frame. Guardian's stdout queue adds up to 64 KiB or 128 chunks, with 8 KiB granted per native read or Router delivery. Stderr retains at most 8 KiB and 64 chunks. |
| Metadata and waiter Inboxes | One row per configured slot, up to 3,072 external bytes per request and up to 64 KiB per metadata outcome or 128 KiB per waiter outcome. An outcome copy walks up to 8,192 nodes at depth up to 64. Each Inbox has at most one outstanding wake hint, independent of slot turnover. |
| Native helper | An input buffer of 32,768 bytes plus the length prefix, an 8 KiB write buffer and eight output buffers of 8,196 bytes each. Child stdio pipes request 8 KiB apiece. |

A Manager waiter turn scans admission and waiter slots and checks active
waiters. Reclaiming a retired record can scan the active waiters again to
settle and prepare copies for that exact lease. The orphan and expiry
passes can do that for each operation slot. A metadata turn scans its
Inbox and sorts accepted requests. Each forget can run the same exact-record
reclamation. Router parses a credited chunk at a time with up to 128 events
per feed and can scan its bounded operation queue during retirement. Turn
counts, reductions and elapsed time measure different kinds of work.

The table accounts for payloads and fixed buffer sites. Total resident
memory also includes data being copied, BEAM and ETS overhead, binary
backing storage, Port and kernel pipes, and the attached tmux process.
Measure binary backing allocations separately from ETS words and
per-process heaps. The borrowed server and copies held by callers have
independent lifetimes. Measure them separately when accounting for a workload.

### Managed execution

`Control.execute/3` uses the same operation slots and a collection request in
the existing waiter Inbox. It waits for wire retirement, detaches the result
for every accepted collector, releases the exact operation lease, then makes
collector copies readable. Ordinary `Operation.await/2` may still return an
acknowledged result before wire retirement. It does not reclaim the record.

Expired or closed collectors settle independently. Failure to prepare the
remaining bounded result copies preserves the record. Expiry after release
can still prevent delivery: `Control.ExecutionError` then reports lost
context. No timeout establishes no effects or authorizes replay. Already
completed waiter copies stay in their fixed Inbox slots until receipt or
caller death. An acknowledged completed row may be reused by a publisher
through an exact-generation compare-and-swap, without waiting for a sweep;
unfinished work cannot be recycled this way.

A managed lease names its original publisher at admission. The Manager keeps
at most one monitor per managed lease and reclaims a dead publisher's record
only after wire retirement, including death before collection registration.
Existing actor events and publisher DOWN signals service this work; no
per-command cleanup process is created. Existing unpublished-lease accounting
still fences a publication that never arrives before its deadline.

After an execution error, a live caller can inspect its retained Operation
until forget, expiry or Manager loss. Death of that original caller also
permits reclamation, even if it passed the handle elsewhere. Use
`Control.submit/3` for retention independent of the submitting process.

### Retained operation records

Accounting finalizes retained records for all observed dead destinations in
one lease scan, matching each epoch and PID together. It preserves acknowledged
results and dispatched uncertainty, and releases no live destination's record.

`LibTmux.Operation` pins its original record, lease and Inboxes. Retained
status and result reads are local. Each await claims a bounded independent
slot and releases its exact alias and monitor on return; timeout does not
stop the operation. Metadata admission errors cannot label existing effects
as unwritten. Canonical failed, skipped and unknown outcomes remain values,
including in bang functions. Forget uses the original lease epoch after
reconnect. Stop validates the authoritative Births owner, epoch and Router
before revoking its generation through reserved capacity; an already-retired
record needs no surviving Births table. Stop closes the whole epoch and may
affect siblings. It is a request, never rollback or native retirement proof.

The retained-record registry finalizes an epoch only after its exact Router
PID has exited. It scans current admission leases, including a consumed
lease whose Router died before storing its first record. Router stores its
record and writing phase before sending, so an absent matching record proves
no write under that ordering. Existing acknowledged results remain intact;
dispatched work without evidence remains unknown. These outcomes retain
their slots until explicit release. Clearing a released record uses its
exact old value, preserving any replacement already published in that slot.
Logical finalization does not prove Guardian/helper cleanup or authorize a
new epoch; Manager must separately establish complete resource retirement.

### Startup actor registration

Startup registration uses one fixed row for three epoch actor roles and its gate.
Each actor records its own PID before side effects. Closing the gate captures
all accepted PIDs in the same CAS; a queued late startup cannot be omitted
between a separate read and close. Router and Guardian bind the supplied
registration to their manager, epoch and original deadline. Guardian also
rechecks actor aliveness and its starting lifetime before opening the driver.
An accepted PID remains owned through actual exit: registration or a pre-open
check can race later closure. Gate closure alone is not native retirement.

### Supervisor requests and native retirement

Manager keeps one asynchronous request to an ordinary Supervisor outstanding
while it accounts for deadlines and metadata. A suspended Supervisor cannot
park that accounting. Closing the reply alias does not cancel a queued
Supervisor action; an abandoned unresolved start leaves cleanup unknown and
blocks replacement. Captured actors remain monitored independently of the
request alias. A Router born without a Guardian exits after the startup gate
closes. A captured pair binds even during closure, including buffered native
retirement events.

Explicit reconnect carries its original deadline through old retirement and
new bootstrap. Replacement requires native proof, actual Guardian and Router
exit, the host's child-finalization acknowledgment and EpochSupervisor exit.
Manager restarts preserve the external lifetime latch and do not reconnect
automatically. The internal qualified cases retain outcomes across reconnect,
forget exact completed leases, and expire retained records. Accepted metadata
work remains owned after caller timeout or alias closure; neither cancels it.

The internal connection Supervisor owns the view and starts EpochHost before
Manager. Its external child-spec factory pins the lifetime across root
restarts. Manager replacement invalidates its old tables; root replacement
also invalidates the view. A surviving view never recovers old operation
evidence. Finite Supervisor shutdown can leave descendants alive; only the
shared unknown/unretired lifetime prevents a replacement helper in that case.
An unsuccessful descriptor handoff after root startup kills the known root
and reports cleanup uncertainty, even after observing root exit.

### OTP supervisor startup

The internal startup adapter passes the remaining initialization budget to
OTP's generic server entry with its source-qualified Supervisor init shape.
OTP stores the adapter as its callback; the adapter delegates the original
module and arguments. A private alias captures the exact Root PID before
delegation so cleanup drains only that Root's racing startup ACK or NACK.
Descriptor publication rechecks the original deadline, and failed handoff
cleanup uses only its remaining budget. OTP still waits for actual Root DOWN
after an initialization timeout; this primitive alone does not prove a strict
caller-return deadline or complete descendant retirement.

The adapter is maintained against
[OTP 29.1.2 supervisor startup](https://github.com/erlang/otp/blob/d199a49a01a2079afb6f2c5c9ae047cd4555e68d/lib/stdlib/src/supervisor.erl#L547-L548)
and [proc_lib timeout cleanup](https://github.com/erlang/otp/blob/d199a49a01a2079afb6f2c5c9ae047cd4555e68d/lib/stdlib/src/proc_lib.erl#L438-L453).
The public Supervisor API has no initialization timeout option. The adapter
rejects runtime OTP majors other than 29, or a library build made with an
Elixir compiled for another OTP major, as `unsupported_runtime` with no-write
certainty before Root startup. Build identity is captured at compilation so
this check cannot demand-load version parsing during a cold startup.
This is a major-version guard, not patch qualification: the support manifest
and reference/tracking runtime checks enforce the declared patch minima and
verify the running Elixir's compiled OTP identity. Passing the guard alone
does not qualify every OTP 29 patch.

When updating OTP support, review the pinned Supervisor initialization shape,
parent handling and `proc_lib` timeout/ACK cleanup. Run the direct adapter,
connection-Supervisor, cold-loader and native startup/ownership checks on the
reference and resolved tracking toolchains before changing the guard. Record
their actual versions; identical resolutions qualify one toolchain pair.

Public `Supervisor.start_link` has no initialization timeout. A temporary
`proc_lib` bridge changes the Root's recorded parent; transferring a link does
not adopt a new parent. An external watchdog that kills a still-linked Root
can kill a non-trapping caller. Replacing the adapter requires a qualified
handoff design as well as a timer. The current isolated dependency remains
private OTP coupling despite these compatibility checks.

The initialization timer belongs to the caller. If that caller dies while
the Supervisor callback is blocked, the Root can outlive its original
deadline: the Supervisor traps the parent's exit until initialization returns.
The adapter does not promise cleanup after untrappable startup-caller death.

Both startup wrappers close their private reply aliases through local BIFs
and zero-time receives. Timeout cleanup does not demand-load the shared reply
helper after Root exit. Isolated loader-gate checks qualify this dependency;
they do not bound OTP's actual-DOWN wait or explain earlier timing failures.

Failed initial startup fences the fresh lifetime even before its first epoch
reservation. If that reservation wins the CAS race, the fence closes only the
first generation. Proven retirement remains intact, and later generations
cannot be revoked by an old failure. Root cleanup uses its generation captured
at startup entry. Manager can remain inert at generation zero with unknown
cleanup through normal shutdown or Host loss, without creating epoch actors.
This fence handles observed startup failures; it does not establish recovery
from untrappable caller or VM death. One lifetime belongs to one connection
Root; concurrent starts sharing that lifetime intentionally fail closed.

### Starting a connection and replacing its handle

`Control.start_link/1` requires an explicit Server, exact existing session ID
and host-qualified lane. It returns `{:ok, root, control}` only after fresh
bootstrap and a bounded ready exchange. Its 1..600000ms timeout includes
preparation, Root startup and handoff; every successful handoff rechecks the
original deadline. The provisional handle stays internal. Accepted ready
replies bind their exact endpoint without a later Births or latest-view lookup.
If startup failed before ready registration, the error retains the original
failure kind. Cleanup fences the lifetime, requests exact-Root termination,
and reports actual Root exit only when observed. Native cleanup can remain
unknown. Ordinary linked-process exits retain their OTP semantics.

`Control.child_spec/1` prepares detached bounded process bytes without I/O.
One lifetime survives its permanent factory's invocations. Each invocation
starts a new startup budget, but a nonfresh lifetime returns inert instead of
automatically attaching. Explicit reconnect requires proven retirement;
unknown cleanup, including generation zero, returns a structured error.
`Supervisor.start_child/2` and `Supervisor.restart_child/2` return fresh handle
info. After automatic restart, terminate and restart that exact child to obtain
the new info; this recovery does not clear unknown cleanup. Retain a distinct
child spec/lifetime per Root, and never use an old handle as a locator.

### Submitting and closing a connection

`Control.submit/3` pins a ready Root view, Manager and epoch. It detaches the
request's binary leaves under a separate 20,000-byte owned-term limit before
claiming a fixed operation slot. One deadline includes validation, admission,
queueing, writing and replies. After claim, pure Operation binding preserves
the handle even if context disappears. A final local gate check can suppress
publication; the reserved lease stays owned. Its original deadline requests
epoch closure; capacity still follows native/destination retirement and
record retention or explicit forget rules. Router and Guardian independently
validate before writing.

`Control.request_close/1` requests whole-epoch closure without claiming a
slot, including when operation and metadata capacity are full. It does not
acknowledge native retirement or roll back siblings. Repeated requests for
the same closing or proven-retired generation succeed; old handles cannot
follow replacement Managers or epochs. Status errors report unknown
certainty about existing work; a rejected new, unadmitted submission reports
no write.

`Control.close/2` waits for native and epoch-actor retirement plus the Host's
epoch-child finalization acknowledgement under its original budget. An
admitted metadata watcher retains its fixed Inbox cell
through settlement, including after caller closure. Metadata settlement
failure blocks replacement. Ready watches never start a failed or closed
epoch. Accepted retirement watches settle before reconnect in the same batch,
independent of slot order. Epoch reservation rechecks metadata and waiter
storage; lost storage cannot authorize replacement.

`Control.reconnect/2` returns the acknowledged endpoint directly. A delayed
caller receives that epoch even if a newer one already exists; its handle
then reports stale. It does not reread the latest view or replay operations.
The Root and retained records outlive ordinary epoch closure. Public lifecycle
errors preserve unknown certainty about existing effects; direct retirement
proof must still be observed within the original close budget.

Strict caller-return startup bounds, connection-wide accounting and
authoritative subscriptions remain unqualified. These component checks do
not qualify those contracts.
