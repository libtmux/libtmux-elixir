# Generate the tmux release map

Maintainers run this generator when adding a tmux release to
`LibTmux.ReleaseMap`. Supply a local tmux Git checkout containing the tags
listed in the generator. It reads each tag's commit, command registrations
and flag grammar, setting aliases, option and hook tables, format table, literal format
registrations and the format-variable table in the native manual. Each line in `priv/tmux/release-map.jsonl` records a release
pin or a change since the preceding tag. A null definition records a removal.

Check the committed data against the tagged sources.

```console
$ elixir scripts/generate_release_map/generate_release_map.exs \
  ~/study/c/tmux \
  --check
```

Omit `--check` to regenerate the data after adding a tag. Run the parser's
fixture and error checks separately.

```console
$ elixir scripts/generate_release_map/tests/generator_test.exs
```
