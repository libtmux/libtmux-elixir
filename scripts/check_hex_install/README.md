# Check an installed Hex release

Use the version being verified in place of `0.1.3`. The script installs
that exact Hex version in a private directory, checks a pure API call,
and executes the native helper from the installed package.

```console
$ elixir scripts/check_hex_install.exs 0.1.3
```

The native probe needs Linux and a C11 compiler. Set `HEX_OFFLINE=1` to
repeat the check with the package and registry entries already cached.
