# Agent instructions

This is the Elixir libtmux implementation. Read [mix.exs](mix.exs), the
current tree and [implementation contracts](docs/implementation.md) before
editing. The core implements immutable indexed capture/filtering, projected queries,
bounded live observation, an optional snapshot tracker, bounded Linux one-shot
execution, retained and managed control operations, scoped connections and
domain actions. `Batch` and `Plan` planners remain planned.

## Which policy applies

- Design, planning, and pull request review decisions: [REVIEW.md](REVIEW.md)
- Setup, checks, and pull requests:
  [.github/CONTRIBUTING.md](.github/CONTRIBUTING.md).
- Documentation, user-facing text, comments, and commits:
  [.github/WRITING.md](.github/WRITING.md), including
  [Examples](.github/WRITING.md#examples) for all reader-facing code.
- Support scripts: what may stay, their language, layout and checks:
  [.github/SCRIPTS.md](.github/SCRIPTS.md).
- Planned contracts and package boundaries: [docs/design.md](docs/design.md).

Each guide is the single home for its subject. `CLAUDE.md` links here.

## Change discipline

- Check the branch and working tree. Preserve unrelated changes.
- Use `rg`, `ag`, or `fd` for searches and `jq` for JSON.
- Reuse existing helpers before adding abstractions. Follow native Elixir
  conventions; sibling ports supply behavioral references, not syntax.
- Keep core runtime dependencies at zero.
- Keep observed values immutable and I/O explicit. Distinguish command
  acknowledgement, operation completion, and cancellation certainty.
- Run the relevant checks and report their scope, whole-command duration,
  and failures or skips. A passing subset does not establish support.

## Shared resources

Future tmux tests and probes must use unique, owned sockets and temporary
directories, with inherited `TMUX`, `TMUX_PANE`, `LIBTMUX_SOCKET` and
`LIBTMUX_SOCKET_PATH` cleared. Never use or stop the default server. Clean up
only resources owned by the run and verify that owned processes exit.
