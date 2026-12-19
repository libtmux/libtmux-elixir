# libtmux_mcp

Run an MCP STDIO server for tmux on Linux. The adapter implements MCP
2025-11-25. Discovery begins with `list_servers`, then uses
`list_sessions` and `list_panes` to obtain exact references. The default
policy authorizes observation commands. Workspace application requires
a host-approved manifest and explicit apply permission.

## Configure the host

Set `LIBTMUX_MCP_CONFIG` to the absolute path of a regular local JSON
file. Keep the policy and manifests on a trusted local filesystem under
host control. Supply each tmux executable and private socket explicitly.
Use trusted tmux configurations. Host-configured aliases and hooks can
change the effects of an observation command.

```json
{
  "servers": {
    "sample": {
      "executable": "/usr/bin/tmux",
      "socket": "/run/user/1000/sample.sock"
    }
  }
}
```

Include a named workspace under `workspaces` to let clients plan it.
Each entry names a configured `server` and an absolute `manifest`
path. Use a trusted workspace file that follows the workspace package's
version 1 schema. Set `allow_workspace_apply` to `true` on that server
to let clients apply returned plans. Supply IDs from the catalogue and
copy the complete references returned by observations, including the
opaque `token`.

Both `capture_pane` and pane streams verify the pane and daemon on the tmux
client that supplies the screen. Keep the native `if-shell`, `list-commands`,
`show-hooks`, and `capture-pane` commands unaliased. Capture qualifies
applicable `after-capture-pane` hooks made only of native `wait-for` commands
with simple channel names and no flag or one of `-L`, `-S`, and `-U`.
Other applicable hooks can share the screen's stdout and return
`unqualified_hook` when the native command succeeds. The client allows
another 64 KiB in its output budget for the hook check, plus the identity
reply. Set `allow_pane_streams` to `true` to allow retained observations.
`list_servers` shows the configured permission.

Replace the policy file atomically to update authority. Each tool
admission uses the current policy. Admitted work can finish under its
original decision. A plan also binds the server paths
and the manifest contents. Replace manifests atomically as well. A
changed manifest requires a fresh plan.

## Build a release from source

Run these commands from `packages/mcp`. Set `LIBTMUX_MCP_CORE_PATH`
and `LIBTMUX_MCP_WORKSPACE_PATH` to the local source directories for
the two dependencies. The core checkout must provide `Server.probe_command/1`
and the `verify: :same_client` option for `Pane.capture/3`. The workspace
checkout must provide `LibTmuxWorkspace.load_file/1` and
`LibTmuxWorkspace.public_journal/1`. Building the Linux reader and core requires
a C11 compiler.

```console
$ MIX_ENV=prod mix release
```

Set up the client to run the release at its installed location. Pass
the absolute config path in the command's environment.

```console
$ ./libtmux_mcp/bin/libtmux_mcp eval 'LibTmuxMcp.CLI.main()'
```

Use stdout for the newline-delimited JSON-RPC connection. The adapter
writes startup and transport diagnostics to stderr.

Use the [Go SDK example](client.md) to discover tools, follow cursors,
and read a pane from an installed release.

## Page and operation limits

- Each input line and encoded response is limited to 64 KiB. JSON
  requests have at most 16 levels and 2,048 nodes. The host policy file
  is limited to 16 KiB and 16 entries in each collection. Each manifest
  is limited to 128 KiB. Startup validation and per-call authority checks
  each have a two-second deadline. A missed deadline closes STDIO.
- Four tool workers can run at once and one can be a workspace apply.
  An additional request reports `busy` when it needs a worker. The
  writer has one dispatched response and up to eight queued. A full
  response queue closes the connection.
- A snapshot enumerates up to 128 results. Each page holds up to 16
  rows within the encoded response limit, including JSON escaping, the
  request ID and the trailing newline. Use the cursor with `next_page`
  to read the rest of that immutable observation. The adapter consumes
  the cursor when it queues the next page. A refusal leaves a
  still-valid cursor available until expiry.
  A session name or pane title over 1024 bytes or with invalid UTF-8
  appears as `null` and is listed in that row's `omitted_fields`.
  The row keeps its exact reference. Pane capture returns up to 8 KiB
  and identifies its UTF-8 or Base64 encoding.
- Exact references are valid for their server ID, daemon incarnation and
  STDIO connection for 60 seconds after issuance. Observe the target
  again after expiry, a server or connection restart, or a change to
  the server's executable or socket.
- Up to 16 cursor, plan, operation, stream, and observation entries are retained
  in the connection. Each entry is limited to 64 KiB of encoded term data.
  Tokens expire after 60 seconds, measured from the last page issued,
  plan creation, operation completion, stream opening, or observation opening.
  A restart clears them. Idle observations stop promptly via an expiry timer.
  An operation whose journal exceeds the retention or response limit keeps its
  outcome and reports `journal_error`.
- Read operations have a five-second core budget. Workspace planning
  and application each have a ten-second core budget. After 12 seconds,
  the adapter requests forced worker termination and reports it with
  unknown certainty once the worker exits.

Use the plan ID from `workspace_plan` as the input to
`workspace_apply`. Once admitted, that ID identifies the operation.
Use `operation_result` with the same ID to inspect its state and journal.
An admitted plan gets one application. Cancelling a request drops its
pending response and leaves admitted work running. EOF finishes the
bounded work and retires the transport. The configured tmux servers
remain owned by their host. This STDIO contract sends complete tool
responses.

## Follow a pane's screen

Call `pane_stream_open` with `server_id` and a returned `pane_ref` to
sample the screen. Keep the returned `stream_id` and `sequence`. Each
`pane_stream_read` takes the same server and stream IDs plus
`after_sequence`, the last sequence the caller has consumed. The stream
samples the screen through one tmux client and checks the daemon and pane
identity from that client before exposing the bytes.

- A changed screen advances the sequence. A read with the current
  sequence and an unchanged screen returns `sample: null`. A sample
  holds up to 8 KiB with `utf8` or `base64` encoding.
- If an older cursor has skipped observed sequences, `gap` gives their
  inclusive `first` and `last` numbers. The response still carries the
  latest complete sample. A future sequence returns
  `stream_cursor_invalid`.
- The adapter observes screens only at open and on admitted reads.
  Transient changes between captures can be missed. A gap counts only
  samples the adapter actually observed.
- One read per stream can run at a time and uses one of the four worker
  slots. Cancellation drops a pending response. A completed observation
  remains available to the same cursor. Bytes already sent can still arrive.
- `pane_stream_close` discards the record. Its `read_in_flight` flag reports
  whether an already admitted read still owns a worker. Such a read
  finishes within its budget and cannot publish another sample for the
  closed stream. EOF clears the records and drains admitted native work.
- A stream stays bound to its approved server and pane for 60 seconds
  from opening. Reads do not extend that lifetime. A disappeared or
  replaced source, failed capture or worker deadline ends the stream with
  `stream_lost` and a cause. An expired, closed or pre-restart token returns
  `stream_unavailable`. Start again from a fresh pane reference.

## Query, buffers, and control-mode observations

- `query_entities` runs a bounded `LibTmux.Query` over `session`, `window`,
  `window_link`, `pane`, or `client` (up to 128 rows within the 64 KiB frame
  limit). `fields` and output keys use `snake_case`; `filter` uses camelCase
  `LibTmux.Filter` wire JSON. Oversized or non-UTF-8 string values return
  `null` and appear in `omitted_fields`.
- `buffer_list` returns up to 128 paste buffers (`name`, `size`, `truncated`).
  `buffer_get` reads up to 8,192 bytes from a named or top buffer and returns
  `data`, `encoding` (`utf8` or `base64`), and `size`. `buffer_set` writes
  1..8,192 UTF-8 bytes and requires `allow_workspace_apply`. Buffer names
  reject control bytes (`\0`, `\t`, `\n`, `\r`).
- `observation_open` attaches a bounded read-only control-mode
  `LibTmux.Observation` (`output_panes: :none`, topology notifications only)
  to a verified `session_ref` and requires `allow_pane_streams`.
  `observation_read` runs in a worker and returns up to 32 events after
  `after_cursor` (plus `gap` and `status`), enforcing the 64 KiB frame limit.
  `observation_close` stops and releases the observation. Retained
  observations are actively expired after 60 seconds and stopped on disconnect,
  cancel, or retention failure.
- Bare-atom tool errors include an actionable `hint` alongside `error`.

## Tool catalogue

| Tool | Purpose | Required permission |
| --- | --- | --- |
| `list_servers` | List approved server IDs, workspaces, and permissions | default |
| `list_sessions` | Page sessions with names and exact references | default |
| `list_panes` | Page panes for a `session_ref` | default |
| `query_entities` | Run a bounded projected `LibTmux.Query` | default |
| `capture_pane` | Read up to 8 KiB of a pane screen (`utf8` or `base64`) | default |
| `buffer_list` | List up to 128 paste buffers and byte sizes | default |
| `buffer_get` | Read up to 8 KiB from a named or top paste buffer | default |
| `buffer_set` | Load 1..8,192 UTF-8 bytes into a paste buffer | `allow_workspace_apply` |
| `next_page` | Fetch the next page for a returned `next_cursor` | default |
| `pane_stream_open` | Open a 60-second screen-sampling stream | `allow_pane_streams` |
| `pane_stream_read` | Read screen changes after `after_sequence` | `allow_pane_streams` |
| `pane_stream_close` | Discard a retained pane stream | `allow_pane_streams` |
| `observation_open` | Attach a read-only topology `LibTmux.Observation` | `allow_pane_streams` |
| `observation_read` | Read up to 32 events after `after_cursor` | `allow_pane_streams` |
| `observation_close` | Stop and release a retained observation | `allow_pane_streams` |
| `workspace_plan` | Plan a host-approved workspace manifest | default |
| `workspace_apply` | Apply a returned `plan_id` once | `allow_workspace_apply` |
| `operation_result` | Inspect an admitted operation's state and journal | default |

Example `query_entities` request (fields use `snake_case`; `filter` uses the
`LibTmux.Filter` wire format with `camelCase` keys):

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "query_entities",
    "arguments": {
      "server_id": "sample",
      "entity": "pane",
      "fields": ["id", "active", "current_command"],
      "filter": {"version": 1, "entity": "pane", "where": {"active": true}}
    }
  }
}
```

## Checks

Set the same two source paths, then run the package tests with an
explicit tmux executable in `LIBTMUX_TEST_TMUX`.

```console
$ mix test --warnings-as-errors
```
