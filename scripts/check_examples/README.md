# Check the packed examples

Set `LIBTMUX_TEST_TMUX` to the executable under test and run the packed
example check from the repository root.

```console
$ MIX_ENV=test mix run scripts/check_package.exs --examples
```

The check imports programs from the archive in separate consumers. It
checks their results and checks that private tmux processes and sockets
retire. The script suite tests wrong output from a packed program and
compiler warnings in the example checker.
