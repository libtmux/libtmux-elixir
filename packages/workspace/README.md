# libtmux workspace

A workspace describes the sessions and windows to create on one running tmux
server. Planning reads the server. Applying an unchanged, already-created
workspace leaves its programs running.

This package is developed alongside libtmux for Elixir. Its Mix task is
available in projects that include the workspace package as a dependency.
The workspace package requires libtmux `~> 0.1.4` with
`LibTmux.Server.probe_command/1`. Development builds use that core change
in the same source checkout.

Save this version 1 manifest as workspace.json. The process inherits the
daemon's environment with the window's environment overlaid. Arguments are
literal strings. The executable name must be nonempty and cannot contain an
equals sign. Each directory must already exist.

```json
{
  "version": 1,
  "sessions": [
    {
      "name": "work",
      "windows": [
        {"name": "logs", "cwd": "/tmp", "argv": ["/bin/cat"], "env": {}}
      ]
    }
  ]
}
```

Set LIBTMUX_SOCKET_PATH to the absolute socket path of the server you own.
Inspect the proposed session and window names.

```console
$ mix libtmux.workspace plan workspace.json --socket "$LIBTMUX_SOCKET_PATH"
```

Apply the manifest, printing a JSON journal of command outcomes and object IDs.

```console
$ mix libtmux.workspace apply workspace.json --socket "$LIBTMUX_SOCKET_PATH"
```

The CLI reads regular files up to 128 KiB. An Elixir caller can use
`LibTmuxWorkspace.load_file/1` to get the validated manifest and the SHA-256
of the exact file bytes, including whitespace.

Each CLI invocation plans against the server it connects to. To retain the
same preconditions across a review, obtain a plan with
`LibTmuxWorkspace.plan/3` and pass that value to `LibTmuxWorkspace.apply/3`.
`LibTmuxWorkspace.Plan.describe/1` omits command arguments and environment
values.

Planning requests reads. A refused guard skips its workspace write and
reports the refusal through a passive probe. Listing commands still run
configured tmux hooks. For daemon-wide read-only behavior, use a server
with side-effect-free read hooks and unaliased native commands.

An occupied session name is a conflict unless the ownership marker, saved
manifest digest and window layout match. The manifest's argv, directory and
environment describe process launch. Programs can change their own state.
Planning records the device and inode of each working directory. Apply checks
them before its first write and before each creation. Keep those directories
stable until the pane starts. tmux can fall back to a different directory if
a path disappears between the check and the native spawn. A command
acknowledgement records that tmux created an object.
A missing acknowledgement leaves the affected session in place. Inspect the
journal and recapture the server before retrying.

For an in-process apply, pass the returned journal to
`LibTmuxWorkspace.compensate/3` to retire sessions created by that operation.
The tmux server checks the ownership marker, attachment count, all window
links and pane identities before removal. A newly attached client, linked
window, respawned pane or renamed window preserves the session. A caller with
the ability to change the daemon's state is trusted. The journal includes
private ownership markers and should stay inside that application. Use
`LibTmuxWorkspace.public_journal/1` to report the journal without those
markers.
