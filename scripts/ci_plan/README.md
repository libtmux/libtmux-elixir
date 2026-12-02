# ci_plan

Plans the native tmux cells of a CI run from
[`priv/tmux/support.json`](../../priv/tmux/support.json) and the event that
started it, so no workflow lists a tmux version.

The `plan` job of `scaffold.yml` runs it and feeds the matrix to the `native`
job. Each cell names a tmux release, tag, branch or commit for `setup-tmux`
to build from source. Try a plan locally with the push event.

```console
$ elixir scripts/ci_plan/ci_plan.exs plan --event push
```

Scopes:

- `edges`: the oldest and newest required release, plus the tracking toolchain
  on the newest. The default for a push, a pull request and a dispatch.
- `full`: every required release. A release, a schedule and a dispatch that
  asks.
- `custom`: the refs a dispatch names, on the reference toolchain or on the
  Elixir and OTP versions it names.

Each cell also carries the Elixir and OTP versions it installs, so the `native`
job reads no file before `erlef/setup-beam` runs: the reference pair from the
manifest, the versions a dispatch named, or for the tracking toolchain the
selectors of `.tool-versions`. The other jobs install
the tracking toolchain before any plan exists, so each workflow spells the two
selectors itself and `ci_workflow_test.exs` holds them to `.tool-versions`.

`--tmate` gives exactly one cell of a dispatch a debugging session. The plan
refuses a list of refs without `custom`, an unusable ref or version, more than
12 custom cells and a session on more than one cell.

## Tests

`tests/` holds the planner tests and two checks that the workflows and the
documents follow the plan:

```console
$ elixir scripts/ci_plan/tests/ci_plan_test.exs
```

```console
$ elixir scripts/ci_plan/tests/ci_workflow_test.exs
```

```console
$ elixir scripts/ci_plan/tests/ci_docs_test.exs
```
