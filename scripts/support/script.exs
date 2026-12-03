defmodule LibTmux.Script do
  @moduledoc false

  @validating_entry {__MODULE__, :validating_entry}

  def run!(entry, path, module) do
    unless Process.get(@validating_entry) do
      compile_entries!([entry])
      require!(path, Path.dirname(entry))
      module.main(System.argv())
    end
  end

  def check_entries!(directory) do
    flat = Path.wildcard(Path.join(directory, "*.exs"))

    nested =
      for file <- Path.wildcard(Path.join(directory, "*/*.exs")),
          Path.basename(file, ".exs") == Path.basename(Path.dirname(file)),
          do: file

    compile_entries!(flat ++ nested)
  end

  def require!(path, relative_to) do
    file = Path.expand(path, relative_to)
    checked!(file, &Code.require_file/1)
  end

  def reject_warnings!(file, diagnostics) do
    if Enum.any?(diagnostics, &(&1.severity == :warning)) do
      raise "script compilation produced warnings in #{Path.relative_to_cwd(file)}"
    end
  end

  # Recompile a launcher with dispatch disabled so a warning anywhere in
  # the file is visible before its command can do any work.
  defp compile_entries!(entries) do
    Process.put(@validating_entry, true)

    try do
      Enum.each(entries, &checked!(&1, fn file -> Code.compile_file(file) end))
    after
      Process.delete(@validating_entry)
    end
  end

  defp checked!(file, compile) do
    {modules, diagnostics} = Code.with_diagnostics([log: true], fn -> compile.(file) end)
    reject_warnings!(file, diagnostics)
    modules
  end
end
