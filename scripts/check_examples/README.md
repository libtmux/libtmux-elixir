# Check the packed examples

Set `LIBTMUX_TEST_TMUX` to the executable under test and run the packed
example check from the repository root.

```console
$ MIX_ENV=test mix run scripts/check_package.exs --examples
```

The check splits a pane with `{:argv, [executable]}` and respawns it through
one-shot commands, including on pristine tmux 3.3. It repeats the split over
borrowed control when `Server.capabilities/2` qualifies the daemon. For a
patched 3.3, set `LIBTMUX_TEST_CONTROL_BACKPORT_SHA256` from its verified
build record. [Backport setup](../../.github/CONTRIBUTING.md#running-ci-against-any-tmux)

The check imports programs from the archive in separate consumers. It
checks their results and checks that private tmux processes and sockets
retire. The script suite tests wrong output from a packed program and
compiler warnings in the example checker.
