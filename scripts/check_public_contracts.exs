loader = Path.expand("support/script.exs", __DIR__)
{_, diagnostics} = Code.with_diagnostics([log: true], fn -> Code.require_file(loader) end)
LibTmux.Script.reject_warnings!(loader, diagnostics)
LibTmux.Script.run!(__ENV__.file, "check_public_contracts/check.exs", LibTmux.PublicContractCheck)
