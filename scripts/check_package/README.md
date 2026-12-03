# Check the package

Run from the repository root to build the Hex archive, verify its contents,
and import it in a separate consumer.

```console
$ mix run scripts/check_package.exs
```

The check names the failed stage and includes the original compiler or
consumer output. Run the package checker tests to exercise archive,
compiler and consumer failures in private temporary projects.

```console
$ elixir scripts/check_package/tests/check_package_test.exs
```
