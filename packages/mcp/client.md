# Read a pane from a Go MCP client

`tools/list` describes each tool's input and result fields. Decode the
JSON object inside `result.content[0].text`. This `list_servers` response
came from a policy that allows observations and names one workspace.

```text
{"id":2,"result":{"content":[{"type":"text","text":"{\"servers\":[{\"id\":\"sample\",\"workspaces\":[\"sample\"],\"allow_pane_streams\":false,\"allow_workspace_apply\":false}]}"}]},"jsonrpc":"2.0"}
```

A JSON-RPC `error` appears as a Go error from `CallTool`. A response with
`result.isError: true` carries tool error data in the same text block.

- `list_sessions` and `list_panes` return `items` and `next_cursor`. Pass
  a non-null `next_cursor` to `next_page` as `cursor` with the same
  `server_id`. An item with `omitted_fields` still has a usable `ref`.
- `capture_pane` returns `screen` with its `encoding`. A stream sample
  uses the same fields. Pass the last consumed `sequence` to
  `pane_stream_read` as `after_sequence`. A null `sample` means no change
  after that sequence. A `gap` covers skipped observed sequences.
- `workspace_apply` returns an admitted `operation_id`. Pass it to
  `operation_result` until `state` is `completed` or `failed`.
  Decode failed polls to read `certainty` and any journal. The outcome
  includes `journal_error` when the journal exceeds a limit.

See [the adapter limits](README.md#page-and-operation-limits) for cursor
lifetimes and [screen streams](README.md#follow-a-panes-screen) for
stream setup and retirement.

## Run the example

The [Go SDK example](examples/read_pane.go) starts a
[source-built release](README.md#build-a-release-from-source), discovers
its tools, and finds a named session across pages. It passes the exact
references through as JSON and prints the first pane's screen.

In a new client directory, use Go 1.25 or later and pin the MCP SDK.

```console
$ go mod init example.com/tmux-reader
```

```console
$ go get github.com/modelcontextprotocol/go-sdk/mcp@v1.8.0
```

Use absolute paths to the example, release executable and host policy.
Choose an existing approved server ID and session name.

```console
$ go run /path/to/libtmux-elixir/packages/mcp/examples/read_pane.go \
    /path/to/libtmux_mcp/bin/libtmux_mcp \
    /path/to/host.json sample review
```
