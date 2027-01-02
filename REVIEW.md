# Code and architecture review

Posture: `experimental` (pre-1.0 Elixir library for `tmux`; align observable
semantics, capability claims, error categories, and target resolution with the
libtmux ports documented at [libtmux.org](https://libtmux.org) while expressing
APIs in native Elixir structs, `@spec` contracts, tagged result tuples, and OTP
supervision).

[Posture](https://github.com/libtmux/.github/blob/HEAD/CONTRIBUTING.md#posture)
defines `experimental`, `stable` and `private`.

Review the complete change against `<base>`, including untracked files. Report
all findings in one pass without editing files. Keep total Markdown links in
this file at `64` or fewer and do not add symbolic links. See
[WRITING.md](.github/WRITING.md) and
[AI_POLICY.md](https://github.com/libtmux/.github/blob/HEAD/AI_POLICY.md).

## 1. Layer ownership

| Layer | Paths | Owns | Must not own |
| --- | --- | --- | --- |
| Observations, schema, and filtering | `lib/libtmux/{snapshot,session,window,window_link,pane,client,selection,filter,query,schema,ref,capabilities,elf,release_map,capture}.ex`, `lib/libtmux/capture/{row,common}.ex`, `lib/libtmux/filter/{evaluator,wire}.ex`, `priv/tmux/{capabilities.json,release-map.jsonl,settings.json,support.json}`, `capabilities.json` | Immutable `Snapshot` graphs, entity structs, `Selection` and `Filter` evaluation, versioned field schemas, capability admission, the generated capability manifest, bounded ELF `DT_NEEDED` inspection, and release maps | Spawning `tmux` processes, holding live OS descriptors, or parsing workspace YAML |
| Actions, settings, and managed programs | `lib/libtmux.ex`, `lib/libtmux/{action,buffer,option,hook,settings,settings_target,program,operation,deadline,error,options}.ex`, `lib/libtmux/action/completion_error.ex`, `lib/libtmux/program/{lifetime,owner,pane}.ex`, `lib/libtmux/operation/lifecycle.ex` | Top-level macro-free facade, domain mutations, binary-safe paste buffers, typed options and hooks, managed terminal program lifecycles, deadlines, shared option validation, and distinction between acknowledgement, completion, and cancellation | Direct raw socket framing bypassing `LibTmux.Transport.*` or `LibTmux.Control` |
| Server lifecycle, supervised control, and transport | `lib/libtmux/{server,control,observation,tracker,command,format,codec,protocol,wire,process_identity,application}.ex`, `lib/libtmux/server/{daemon,probe}.ex`, `lib/libtmux/control/*.ex`, `lib/libtmux/transport/{oneshot,native,reply}.ex`, `lib/libtmux/transport/native/{driver,protocol}.ex`, `c_src/owned_io.c`, `mix_tasks/compile.libtmux_io.ex` | Private `Server` lifecycles, OTP control-mode supervision, `%begin`/`%end`/`%error` pairing, split-frame and octal decoding, bounded C11 owned I/O, and process-identity verification | Workspace file formats (`tmuxp`) or MCP tool schemas |
| Extension packages | `packages/workspace/`, `packages/mcp/` | Workspace plan loading and MCP server adapters built on the public `LibTmux` API | Calling internal modules directly or shelling out to raw `tmux` when `LibTmux` owns the operation |
| Tests, examples, and check scripts | `test/`, `examples/`, `scripts/` | Isolated `TMUX_TMPDIR` ExUnit suites, packed executable examples, and warning-free Elixir contract/link/package checks | Connecting to the default `tmux` server, shipping Python or shell scripts, or keeping comparison oracles |

### Changing the map

Do not `BLOCK` against `<base>:REVIEW.md`'s prior owner row when a pull request
migrates an invariant cleanly to a single owner, updates callers, tests, and
`REVIEW.md` in the same diff, and states the old and new owner in the pull
request description. Before blocking on placement, state the strongest case
that the change is a valid boundary adapter or ownership transfer and explain
why that case fails.

### Rejected here

- **Pythonic mutable objects, untyped string maps, or missing public specs**:
  Express the contracts the ports share, documented at
  [libtmux.org](https://libtmux.org), with immutable Elixir structs, explicit
  `{:ok, value} | {:error, reason}` tagged tuples (or documented `!` raisers
  where idiomatic), `@type` and `@spec` declarations verified by
  `scripts/check_public_contracts.exs` and `scripts/check_consumer_types.exs`,
  and zero core runtime dependencies. Keep `## Python typing` instructions out
  of repository guides.
- **Swallowed errors, private types in public specs, or compiler warnings**:
  Block bare `try`/`rescue` blocks that discard failure reasons, `_ =` on
  fallible transport calls, private types referenced from public `@spec` or
  `@type` definitions, and silenced Elixir 1.20 type or compiler warnings.
- **Fixed `Process.sleep` synchronization or default-socket access**: Isolate
  live `tmux` runs in private `TMUX_TMPDIR` directories (`tmux -L <socket> -f /dev/null`
  or `LibTmux.Server.start/1` with inherited `TMUX*` and `LIBTMUX_SOCKET*`
  cleared), wait on bounded control events, format queries, or
  `LibTmux.Test.Processes` start-time checks instead of fixed sleeps, and
  verify owned OS children exit on teardown.
- **Unverified capability claims**: `README.md`, ExDoc `@moduledoc`/`@doc`
  prose, `docs/`, and [priv/tmux/capabilities.json](priv/tmux/capabilities.json)
  must claim only features implemented and exercised by tests in this
  repository. The root `capabilities.json` is generated from that table's
  `claims`; block a hand edit to it.
- **Lower-layer format leaks**: Core `lib/libtmux/` modules must not parse
  `packages/workspace` schemas, inspect `packages/mcp` payloads, branch on
  ExUnit environment flags, or carry test-only struct fields.

## 2. Interoperability and runtime checks

1. **Rule, owner, and siblings**: Derive the invariant from `<base>` before
   trusting the diff's framing. Trace to the first module where the rule breaks
   and check sibling entry points (one-shot vs supervised control paths,
   session/window/pane actions, single vs filtered `Selection` queries, and
   owned vs borrowed `Server` scopes).
2. **Control-mode and subprocess lifecycle**: Check split-frame reads, hostile
   byte and octal escape decoding, `%begin`/`%end`/`%error` pairing, receive
   buffer bounds, `c_src/owned_io.c` descriptor cleanup, and partial multi-step
   failure state (distinguishing command acknowledgement, operation completion,
   and cancellation certainty).
3. **Clean-room specification discipline**: Derive wire and control-mode
   parsers from `tmux(1)` documentation, black-box `tmux -C` runs, and
   permissive (`MIT`, `ISC`, `BSD`, `Apache-2.0`) workspace specifications.

## 3. Regression baseline and decision

- **Baseline selection (for bug fixes and behavioral changes)**: Reproduce the
  failure on `<base>` before the fix. When a follow-up commit fixes a defect
  introduced earlier in the same open pull request that did not exist on
  `<base>`, cite `<pre_fix_head>` and prove the regression test fails there.
- **Test bite and real owners**: Exercise the real owning module rather than
  mocking it. Confirm that reverting non-test production changes in `lib/`,
  `c_src/`, `mix_tasks/`, and `packages/*/{lib,c_src}/` while keeping `test/`
  at `HEAD` makes the regression test fail for the expected reason.
- **Decision**: Emit `BLOCK` or `NO FINDINGS` (plus optional non-blocking
  `NOTE` items). Every `BLOCK` must cite the file and invariant or failing
  input, and state a concrete test, command, or code observation that would
  prove the finding wrong.

## 4. Verdict

These rules decide which findings block.

- **Base run**: A finding that code misbehaves shows its check run on `<base>`
  and on the change, with one line of output from each.
- **Existing and separate**: Behavior `<base>` already has does not block.
  Report it as a `NOTE`, unless the change adds a promise the behavior breaks;
  then the broken promise is the finding.
- **Unverified**: A gate nobody ran is unverified. Name the command that would
  run it. It holds the merge until someone runs it, and it does not make the
  verdict `BLOCK`.
- **Behavior defects**: A behavior defect blocks when a caller can reach it in
  a supported environment, or when it breaks a promise in the pull request
  description, a docstring, help text or the changelog. Otherwise it is a
  `NOTE`.
- **Checks and claims**: A weakened check, a rule written in a second place and
  a behavior claimed as tested with no test that bites block whether or not a
  caller reaches them.
