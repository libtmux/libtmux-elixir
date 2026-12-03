{_, diagnostics} =
  Code.with_diagnostics([log: true], fn ->
    Code.require_file("generator.exs", __DIR__)
  end)

if Enum.any?(diagnostics, &(&1.severity == :warning)),
  do: raise("release map generator emitted warnings")

LibTmux.ReleaseMap.Generator.main(System.argv())
