# Check consumer type diagnostics

Compile the repository's consumer fixtures and compare the diagnostic
messages required by the check.

```console
$ mix run scripts/check_consumer_types.exs
```

Each fixture appears in the JSON output with its expected result and
observed diagnostics. A missing expected warning fails the check. The
`observe` case records the compiler's behavior for the given program.
