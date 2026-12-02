# Check or regenerate the schema reference

Check that the generated schema reflects the compiled observation and
filter definitions.

```console
$ mix run scripts/generate_schema.exs --check
```

After changing those definitions, rerun without `--check` to update the
source document.

```console
$ mix run scripts/generate_schema.exs
```
