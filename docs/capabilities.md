# Check the connected daemon's tmux features

Call `Server.capabilities/2` for a server descriptor or `Control.capabilities/2`
for an established control connection. The release comes from the daemon;
a different client executable does not change the decision.

## Observe the server and connection

With tmux on `PATH`, run this program from the checkout:

```console
$ mix run examples/capabilities.exs
```

<!-- example: examples/capabilities.exs -->

```elixir
alias LibTmux.{Capabilities, Command, Control, Server}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

Server.with_owned([executable: tmux], fn server ->
  {:ok, report} = Server.capabilities(server, native_commands: true)
  {:ok, %{name: "split-window"}} = Capabilities.command(report, "split-window")

  event_wait =
    case Capabilities.require(report, "event-wait") do
      {:ok, %{scope: :tmux_primitive}} ->
        command = Command.new("wait-for", ["-E", "-l", "pane-created"])
        {:ok, %{stdout: ""}} = Server.run(server, command)

        "available"

      {:error, %{kind: :unsupported_feature, certainty: :no_write}} ->
        "refused"
    end

  {:ok, %{value: %{id: id}}} =
    Server.new_session(server, "capabilities", command: {:argv, ["/bin/cat"]})

  {:ok, same_instance} =
    Control.with_connection(
      [server: server, session: {:existing, id}, lane: :host_qualified],
      fn control ->
        {:ok, connected} = Control.capabilities(control)
        same_daemon = connected.server_instance == report.server_instance
        same_daemon and is_reference(connected.epoch)
      end
    )

  IO.puts(
    JSON.encode!(%{
      daemon: report.daemon_version,
      event_wait: event_wait,
      same_instance: same_instance
    })
  )
end)
```

<!-- /example -->

On tmux 3.8 it prints:

```text
{"daemon":"3.8","event_wait":"available","same_instance":true}
```

On tmux 3.3, `event_wait` is `"refused"`. That branch sends no event-wait
command. The server is private, so its empty configuration establishes the
bootstrap and control prerequisites below. `Server.with_owned/2` stops its
server and panes; `Control.with_connection/2` retires its client.

## Check a named primitive

`Capabilities.status/2` returns a decision; `supports?/2` returns a boolean;
`require/2` returns the supported decision or an error before dispatch. All
three are pure. For unknown IDs, `status/2` and `require/2` return
`unknown_feature`, and `supports?/2` returns `false`. An unsupported decision
returns `unsupported_feature` with its required and observed versions.

The `since` value is the first qualified tmux release within this project's
supported range. An older tmux can already provide the primitive.

| Feature ID | Native prerequisite | Supported floor |
| --- | --- | --- |
| `event-wait` | Event subscriptions with `wait-for -E` | 3.8 |
| `event-wait-claim` | Consume a specific pending event waiter with `wait-for -E -w` | 3.8 |
| `format-argument-quote` | Quote an argument token with the `q/a` format modifier | 3.7 |
| `capture-trim-blank-cells` | Trim blank cells with `capture-pane -T` | 3.4 |
| `pane-split-with-id` | Split a pane with literal argv and report its ID | 3.3 |
| `pane-retain-on-exit` | Set retention and exit banner options on a pane | 3.3 |
| `pane-identity-formats` | Read pane PID and dead-state formats | 3.3 |
| `pane-screen-capture` | Capture a pane's rendered screen | 3.3 |
| `pane-literal-keys` | Send literal text or named keys to a pane | 3.3 |
| `pane-kill` | Remove an exact pane | 3.3 |
| `pane-generation-fence` | Mark a pane with its terminal and start command, clear the mark on respawn and guard a same-queue action | 3.8 |
| `pane-rendered-history` | Observe retained and discarded rows around rendered capture | 3.8 |

Each decision links to the pinned tmux source for that primitive.

### Known releases

This version of the library knows tmux 3.3, 3.3a, 3.4, 3.5, 3.5a, 3.6, 3.6a,
3.6b, 3.7, 3.7a, 3.7b, 3.7c, 3.8, 3.8a and 3.8b. Any other release returns
`unsupported_version` with the observed release and minimum, and so do
`Program` and a borrowed `Control` start on it. That includes patches,
prereleases and releases newer than the list: a new tmux release needs a
library update that adds it. Check the list before upgrading the tmux server.
`Option` and `Hook` actions accept the shorter list that
`LibTmux.Settings.sources/0` returns, and refuse others with
`unsupported_release`.

See the [tested runtime combinations](implementation.md#packages-and-support).

## Read the published claims

The root `capabilities.json` lists the release gates behind public functions,
in the form the libtmux documentation reads from every port. Each claim
carries an ID the ports share, the first release that passes the gate, and
the functions that return `LibTmux.Error` below it.

| Claim | Functions | First release | Refusal below it |
| --- | --- | --- | --- |
| `control-mode` | `Control.start_link/1`, `with_connection/2`, `with_connection!/2` and `child_spec/1` on a [borrowed server](managed-control.md#borrowed-servers) | 3.7 | `unsupported_feature`, unless the build has a verified backport digest |
| `program-argv` | `Program.start/4` and `run/4`, which take a literal argv | 3.8 | `unsupported_program_profile` |
| `program-owned` | `Program.capabilities/3`, `start/4` and `run/4` | 3.8 | `unsupported_program_profile` |

`program-argv` lists the owned-program functions alone. `Pane.split/3` and
the other actions that take `command: {:argv, [...]}` check no release.

`program-owned` lists in `commands` every tmux command and flag of an owned
program, from the `list-commands` probe to `kill-pane`. `program-argv` lists
the `split-window` that carries the argv. A native test records a program's
tmux clients and fails on a command or flag `program-owned` leaves out.
`control-mode` lists the `attach-session` alone. Its functions also send
`list-commands -F` before the attach and `display-message -p` with it.

The gates read the `claims` in `priv/tmux/capabilities.json`, and
`mix run scripts/generate_capabilities.exs` writes the manifest from the same
table. Change a claim there, then regenerate; do not edit the manifest.

## Read a daemon's advertised commands

Pass `native_commands: true` to `Server.capabilities/2`. Then use
`Capabilities.command/2` with an exact canonical name. The returned map
gives the canonical name, alias and native usage. The usage exposes tmux's
advertised flags. It does not establish flag introduction, backport history
or behavior for a particular build.

The additional listing shares the observation deadline. Each row must
match the daemon's release, PID and start time before the second identity
check. Reports from a default or Control observation have no inventory.
All command observations require the same native bootstrap described below.

## Preserve the observation boundary

- A `Server` remains an unbound descriptor. Discovery takes two bounded native
  observations and checks the daemon's OS identity around them. Its report
  does not reserve the socket or remove a later one-shot check/use race.
- Discovery reserves the native, unaliased `list-commands` bootstrap. On an
  existing server, keep that command unaliased throughout the call and exclude
  concurrent administrative configuration changes. Discovery does not inspect
  or repair configuration before trusting its bootstrap.
- A `Control` report stays on its already established epoch. Its field read
  inherits the connection's [host qualification](managed-control.md#before-you-start)
  for hooks, aliases and other writers. It does not reconnect or change
  transport. Both `:borrowed_control` and `:pane_exit_reporting` stay `nil` on
  control reports. Mixed client/daemon connection limits remain in
  [implementation status](implementation.md).
- On one-shot reports, `:pane_exit_reporting` checks whether the daemon
  reliably reports retained pane exits without waiting for another child.
  Releases from tmux 3.6 onward report `:upstream_release`. On older Linux
  daemons, the check inspects ELF `DT_NEEDED` entries on `/proc/<pid>/exe`
  with a bounded pure-Elixir reader and reports `:utempter_linked`,
  `:unlinked_build`, `:static_executable`, or `:unreadable_executable`. It
  cannot detect `libutempter.a` linked statically into a dynamic executable;
  non-Linux `< 3.6` daemons report `:unreadable_executable`. The library never
  signals a borrowed daemon to recover a lost `SIGCHLD`.
- Both calls use one monotonic timeout, default 1000ms, with the existing
  bounded transport and cleanup errors. A timeout is not authority to replay.
- A report describes the daemon at the time of discovery. `Program.run/4`
  checks the current daemon and pane before starting an application.
  See [owned programs](owned-program-concept.md).

Use `LibTmux.ReleaseMap.lookup/2` to look up a command, flag, setting, hook or
format in a tagged tmux release without connecting to a daemon. See the
[release lookup example](api-examples.md#choose-a-native-release).
The [MCP package guide](../packages/mcp/README.md) exposes its own tools for observing
panes and applying authorized workspaces.

## Distro pane-exit limits and safe logging

- **Distro `libutempter` pane-exit stalls (`tmux < 3.6`).** Some distribution
  packages (for example Ubuntu's tmux 3.4) link `libutempter`. While its helper
  runs, the server's `SIGCHLD` handler can be temporarily cleared and a dying
  pane's exit signal dropped, leaving the pane dead with no exit status until
  another `SIGCHLD` arrives. Inspect `caps.pane_exit_reporting.state` from
  `Server.capabilities/2` (`%{state: :qualified | :unverified, ...}`);
  `LibTmux.Tracker` automatically enables bounded fallback polling when it is
  not `:qualified`. The library never sends `SIGCHLD` to borrowed daemons.
- **Secret-safe owned servers (`env_policy: :minimal`).** `Server.start/1` and
  `Server.with_owned/2` default to `env_policy: :minimal` so host API keys and
  tokens are not copied into tmux's server environment. Pass
  `env_policy: :inherit` only when you intentionally need ambient variables.
- **Debug logs (`tmux -vv`).** tmux's `-vv` server and client logs record the
  process environment verbatim. Never attach or share raw `tmux -vv` logs
  without removing environment lines first, and rotate any credentials that
  were captured in a shared log.
