# Check public contracts

Run from the repository root to check public functions, specs, types and
compiled documentation.

```console
$ mix run scripts/check_public_contracts.exs
```

Pass `--output` with a new file path for the detailed JSON report. The
check exits with an error for missing declarations or when a public
declaration names a private type. It reads compiled declarations, so use
the compiler fixture check for type inference.
