# Implementation contracts

This page records the selected implementation boundaries. The implemented core
includes capture/filtering, bounded one-shot execution, persistent retained
and managed control, scoped connections and create/split/rename/input/capture actions.
Query, Batch/Group/Plan and Observation/Tracker remain planned. The
[owned program concept](owned-program-concept.md) runs applications on an
exclusive Linux tmux 3.8 daemon. See [design](design.md) for the observation
and execution model.

## Packages and support

The root project owns the `libtmux` Hex package and `LibTmux` namespace.
Installed checks must use packed artifacts outside this repository. Core has
no third-party runtime dependencies.

The implementation targets Elixir 1.20.4 or newer patches in the 1.20 line,
OTP releases at or above 29.1.2 and below 30, and tmux 3.3 or newer. These are
version requirements. The required cells below qualify implemented cases;
they do not establish support for every later tmux release or planned feature.
The development selectors remain `elixir 1.20` and `erlang 29`. Resolve the
selected Elixir build for OTP 29 and record its compiled/runtime identity.
The selectors do not expand the tested support range to OTP 29.0.

Borrowed managed control requires a build with the control cleanup fix,
first included in tmux 3.7. On pristine 3.3 and 3.3a, a disconnect during
attachment can stop the daemon and its sessions. The native suite has
observed this on both releases. See [ownership](ownership.md#accounting-and-scope).

On unpatched tmux builds before 3.6 linked with `libutempter`, a retained
pane's `exit_status` can stay unset and `pane-died` can be delayed until
another child exits. For timely native exit reporting, use tmux 3.6 or later
or a build with the [upstream fix](https://github.com/tmux/tmux/commit/fa5f3cef3d651b0eb9abfa77fc37ccade81679b5).

On Ubuntu 24.04's `tmux 3.4-1ubuntu0.2` linked with `libutempter`,
a snapshot can report `dead: true` with `exit_status: nil` after Linux has
observed the pane process exit. In a private two-process check, another
child's exit allowed tmux to report the original status (23) and run its
`pane-died` hook. Source-built tmux 3.8 reported both before the second
child exited. Keep an absent status distinct from an exit code of zero.

[The support manifest](../priv/tmux/support.json) records the reference
cells and the tmux releases to build. Required Linux cells are tmux 3.3, 3.3a,
3.4 and 3.8 on Elixir 1.20.4/OTP 29.1.2, plus the resolved development
pair. A push and a pull request run the oldest and newest, 3.3 and 3.8, and
a release runs them all. Add versions when an introduced feature or regression needs its own
evidence. macOS remains optional. Missing required prerequisites fail a
required cell; they cannot become successful skips.

Capability discovery qualifies matched tmux 3.3 and 3.8 client/daemon pairs.
One-shot discovery also observes a 3.3 daemon through a 3.8 client. That mixed
pair currently fails to establish the existing control connection before
discovery can run; [control qualification](https://github.com/libtmux/libtmux-elixir/issues/5)
retains that limitation. `Control.capabilities/2` reports only over an already
established native epoch and does not repair or replace a connection.

Server discovery reserves the native, unaliased `list-commands` bootstrap for
the whole call, excluding concurrent administrative configuration changes.
Control discovery inherits its established lane's hook, alias and writer
qualification. Neither call inspects or repairs those prerequisites. See
[daemon features](capabilities.md) before using an existing server.

## Public responsibilities

| Surface | Contract and critical proof |
| --- | --- |
| `Server` | Explicit executable and environment, a socket by path, by name or left to tmux, and transport. Connect does not create a server; `start/1` and `with_owned/2` start a private one and `stop/2` retires it. Client retirement leaves borrowed sessions running on builds with the control cleanup fix. |
| `Capabilities` | Named native tmux prerequisites from the observed daemon. Server discovery is a bounded one-shot observation; Control discovery preserves its established epoch. Reports are data, not implemented Program APIs or mutation authority. Unknown feature IDs and release profiles refuse. |
| `Session`, `Window`, `WindowLink`, `Pane`, `Client` | Typed immutable observations with exact IDs. Link context belongs to WindowLink. Preserve counts and reject conflicting repeated physical rows. |
| `Snapshot` | Indexed graph, incarnation, capture interval and scoped coverage. Differentiate unloaded, unavailable, known nil, empty and invalid data. Capture validates references with bounded retry. |
| `Selection` | Ordered materialized Enumerable, cached size, ordinary element equality, no I/O. Data filtering and native predicates have separate entrypoints. Checked cardinality stops at the second match. |
| `Filter` | Validated portable data, keyword/map normalization, correlated relations, explicit wire names and path errors. No atom creation or implicit regex dialect. |
| `Query` | Non-enumerable plan with explicit fetch. Explain coverage, identity, order, attachment effects and error-equivalence status. |
| `Command` and `Format` | Distinct argv, tmux syntax and format encoding. Raw syntax is a trusted escape hatch and cannot silently enter a reusable qualified lane. |
| `Settings` | Pure option and hook catalogues for the pinned tmux releases. Exact names, scope and value shape come from each upstream option table. |
| `Option` and `Hook` | Named one-shot reads and writes with release-specific scope checks. Local, inherited and effective option values have separate read modes. Hook writes acknowledge a configured command. |
| `Batch`, `Group`, `Plan` | One command representation with stable node IDs. Independent continue-on-error, ordered fail-fast and output dependencies remain distinct. |
| `Operation` | Bounded admission and retained inspection, one caller settlement, one final node classification and separate wire retirement. |
| `Observation` | Explicit registration before action, bounded retention/demand and cursor/gap semantics. Capture is separate screen state. |
| `Tracker` | Optional owner of the same Snapshot graph. Retained reads expose status and never refresh or wait for readiness. |
| `Program` | Private tmux 3.8 pane, literal argv, gated application release, guarded input and capture, direct exit evidence and owned cancellation. |

Future server/session/window/pane/client operations extend managed settings
and formats. The current domain surface covers detached session/window creation
on existing servers, split, rename, separate literal
and named input, and bounded one-shot screen capture. Preserve server/session/window scope and local/inherited/effective
option distinctions. Literal text and named keys are different operations.
Configured hooks and aliases are part of lane qualification; never disable
them silently to make attribution easier.

## Ownership and failure

Use supervised OTP processes around connection epochs and operation
lifetimes. One epoch owns its writer/parser/router subtree; the final writer
checks epoch and operation identity immediately before sending. A dead
epoch cannot admit more work or lend its writer to a replacement. Reconnect
does not replay queued or uncertain mutations.

A caller can settle while the operation continues gathering evidence.
Routing capacity is reusable only after wire retirement. Finish a partially
written line under its original owner or close the epoch before writing
anything else. A group error can remove suffix commands without reply
blocks; use a separately attributable fence or retire the lane. Preserve
aggregate output and unknown attribution when individual results are unproved.

Strong incarnation-bound mutation requires an existing qualified live
connection. Never fall back to one-shot or replacement-connection execution.
One-shot identity checks expose their remaining check/use race. Exact IDs
never fall back to positions when an object disappears.

Convert each positive millisecond timeout once into a monotonic budget for
queueing, writes, replies and required proof. One error envelope carries
kind, phase, certainty, retryable, path and bounded details/partial results.
Domain bang actions return completed values or raise with the original
unsuccessful result. Control and Operation bangs raise API/context errors;
canonical failed, skipped and unknown command outcomes remain values.
Retryable never authorizes mutation replay. Command acknowledgement does
not prove external process completion.

Bound parser carry, frames, queues, Port delivery, BEAM mailboxes, captures,
stderr, pending calls and retained results together. A later bounded queue
does not fix an upstream unbounded mailbox. The Linux one-shot transport
uses an owned C helper with explicit read credits and process-tree
retirement; ordinary Port busy limits do not bound inbound delivery.
Mix builds the helper from shipped source, requiring a C11 compiler but no
third-party runtime package or NIF. See [ownership](ownership.md) for
per-call memory accounting, cleanup limits and escript deployment recipes.
Persistent admission, epoch ownership and managed reclamation are
implemented. The [connection accounting](ownership.md#connection-accounting)
describes retained payloads, buffering and owner work.
A third-party runtime dependency remains outside the core contract unless
the user separately approves a measured critical exception.

## Capture, filtering and observation

The [conservative codec](encoding.md) uses one free-form field per response,
with explicit versioned encoding before printing and one framing newline.
Snapshot capture batches versioned rows in bounded listings. After a retired
response overflow, it can subdivide pane listings and read physical entities
individually. Raw mode requires a
separately qualified raw source. Restricted ID/numeric
fields may share a validated format. US/RS with tmux `q` is not a safe
delimiter scheme. More efficient encodings must first pass hostile-byte
round trips at every required release. Never decode quoting by shell evaluation.

Selection validation checks fields, types and required coverage before
iteration, including empty selections. Local callbacks keep Enum truthiness
and ordinary exceptions. Filter data preserves Boolean identities,
some/every/none correlation, optional to-one semantics and relation counts.
Reject duplicate keyword keys recursively. External JSON has whitelisted
names and finite byte/depth/node/list budgets, rejects trailing data, and
rejects duplicate keys before map conversion loses them.

Query reference execution captures required coverage and evaluates locally.
Pushdown is enabled only where both necessary-condition implication and
observable decode/validation/coverage error equivalence are qualified.
Capture complete relations independently from candidate root filtering.
Apply residual predicates before contextual deduplication, order and limit.
Unsupported optimizations retain reference behavior.

Authoritative subscriptions require complete expansions proven line-safe
or losslessly encoded for the connected release. Unsafe required fields
fail registration. Only explicitly optional fields may remain untracked.
Opaque raw streams cannot update authoritative state or share command-reply
correlation. Observer scope follows the attached session and attachment
effects require explicit policy.

Do not treat `pause-after` as end-to-end subscriber demand. Keep bounded
retention and explicit gaps on overload, scope loss or reconnect. Tracker
bootstrap/reconciliation has finite time/work/byte budgets. Unknown event
ordering invalidates coverage; stale buffered events cannot overwrite a
newer baseline. Prior-epoch refreshes cannot publish into a new epoch.

## Qualification sequence

The saved implementation epic owns task identity and progress. Its research
approvals do not pass implementation gates. Qualify package/fixture and pure
codec boundaries first, then bounded one-shot capture, local query semantics,
persistent control and domain operations. Batch/planner, observation/runner
and consumer tasks build on those contracts.

The final gates include all required Linux cells, three packed consumers,
executed examples and teardown, rendered ExDoc/reference links, and a complete
shared-site build tied to separate library/exporter identities. Benchmark
the same semantic workload across selected modes only after results/effects
and attribution agree. Record independent architecture and final adoption
reviews with exact inputs and findings.

Shared-site publication stays pending until separately authorized and
externally verified. Package releases require separate authorization.
