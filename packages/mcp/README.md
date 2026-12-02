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

`capture_pane` verifies the pane and daemon on the tmux client
that supplies the screen. It uses the native `if-shell`, `list-commands`
and `capture-pane` commands and requires hooks that preserve framing.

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
`LibTmuxWorkspace.public_journal/1`. Released core 0.1.3 predates verified
capture and the identity probe. Building the Linux reader and core requires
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
- A snapshot enumerates up to 128 results, 16 per page. Use the
  single-use token with `next_page` to read the rest of that immutable
  observation. Pane capture returns up to 8 KiB and identifies its
  UTF-8 or Base64 encoding.
- Exact references are valid for their server ID, daemon incarnation and
  STDIO connection for 60 seconds after issuance. Observe the target
  again after expiry, a server or connection restart, or a change to
  the server's executable or socket.
- Up to 16 cursor, plan and operation entries are retained in the
  connection. Each entry is limited to 64 KiB of encoded term data.
  Tokens expire after 60 seconds, measured from the last page issued,
  plan creation or operation completion. A restart
  clears them. An operation whose journal exceeds the retention limit
  keeps its outcome and reports `journal_error`.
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

## Checks

Set the same two source paths, then run the package tests with an
explicit tmux executable in `LIBTMUX_TEST_TMUX`.

```console
$ mix test --warnings-as-errors
```
