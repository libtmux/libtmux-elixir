# Check or regenerate the capability manifest

The root `capabilities.json` tells the libtmux documentation which tmux
release each gated feature needs. It is generated from the `claims` in
`priv/tmux/capabilities.json`, the table the library's release gates read.
Do not edit it by hand.

The unit suite and this script's tests fail when the manifest differs from
that table. Check it directly:

```console
$ mix run scripts/generate_capabilities.exs --check
```

After changing a claim, or a primitive a claim names, rerun without `--check`
to rewrite the manifest.

```console
$ mix run scripts/generate_capabilities.exs
```
