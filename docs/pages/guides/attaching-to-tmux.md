---
port: elixir
route: guides/attaching-to-tmux
title: Attaching to tmux
description: Connect to an existing tmux server and find a session with Elixir.
sidebar:
  label: Attaching to tmux
  group: Guides
  order: 3
tableOfContents: true
---

Select an explicit socket, capture the existing server, and find the `work`
session. The program prints its name and leaves the server running. A missing
server or session ends the program with an error.

This controls tmux from Elixir. To open a session in your terminal, use
`tmux attach-session`; the [shared guide](../../../tmux/guides/attaching-to-tmux/)
covers interactive attachment and detaching.

## Connect to an existing server

Save the complete program as `connect.exs`. The environment variable
`LIBTMUX_SOCKET_PATH` selects the existing server, and `print_work` connects
to it and finds `work`. Without a socket path, `Server.start/1` starts a
private server. The program creates `work`, reads it through a second
descriptor, then stops the owned server with `Server.stop/2`.

The first line installs libtmux 0.2.2 from Hex.

```elixir title="connect.exs" role="program"
Mix.install([{:libtmux, "0.2.2"}])

alias LibTmux.{Selection, Server, Snapshot}

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"

print_work = fn socket ->
  server = Server.new(executable: tmux, socket: socket)
  snapshot = Server.snapshot!(server)
  session = snapshot |> Snapshot.sessions() |> Selection.one!(name: "work")
  IO.puts(session.name)
end

case System.get_env("LIBTMUX_SOCKET_PATH") do
  value when value in [nil, ""] ->
    {:ok, owner} = Server.start(executable: tmux)

    try do
      Server.new_session!(owner, "work", command: {:argv, ["/bin/cat"]})
      print_work.(owner.socket)
    after
      :ok = Server.stop(owner)
    end

  socket ->
    print_work.(socket)
end
```

[`Server.new/1`](../../reference/libtmux-server-new-1/) describes a server that
already exists and performs no I/O. [`Server.snapshot!/2`](../../reference/libtmux-server-snapshot-bang-2/)
reads tmux and returns captured state, or raises the structured capture error.
[`Snapshot.sessions/1`](../../reference/libtmux-snapshot-sessions-1/) selects
sessions from that state without contacting tmux again, and
[`Selection.one!/2`](../../reference/libtmux-selection-one-bang-2/) requires
exactly one match. Reading or filtering captured values does not refresh them.

The descriptor built by `Server.new/1` borrows the selected socket. Only the
private-server branch holds the owned descriptor passed to `Server.stop/2`.

## Setup and run

Use an empty directory on Linux with Elixir 1.20.4 or newer, Erlang/OTP 29.1.2
or a newer 29.x release, a C11 compiler, tmux 3.3 or newer, and access to
hex.pm.

```console
$ elixir connect.exs
```

The program prints `work`. To use your own existing server, set
`LIBTMUX_SOCKET_PATH` to its socket before running the program; it prints
`work` and leaves that server running.

## Find or create a session

Reading a session does not reserve its name. If your application creates a
session after an unsuccessful lookup, another client may create the same name
between those operations. Handle the creation error as well as the lookup.

[Mental model](../../concepts/mental-model/) and
[Observations](../../concepts/observations/) explain what a snapshot holds.
[Capture a pane and read it](../../examples/capture-and-read/) is a complete
program that runs against an isolated server.

The [library source revision](https://github.com/libtmux/libtmux-elixir/tree/25c22e6cacf86930fd13aedfd6d9f840efd027ad)
records the implementation used by this example.
