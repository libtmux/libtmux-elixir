defmodule LibTmux.ScriptSuite do
  @moduledoc false

  def main(_arguments) do
    scripts = Path.expand("..", __DIR__)
    files = Path.wildcard(Path.join(scripts, "*/tests/*_test.exs"))
    if files == [], do: raise("no script test files found")

    LibTmux.Script.check_entries!(scripts)
    ExUnit.start()

    for file <- files do
      tests =
        file
        |> LibTmux.Script.require!(scripts)
        |> Enum.any?(fn {module, _beam} ->
          function_exported?(module, :__ex_unit__, 0) and module.__ex_unit__().tests != []
        end)

      unless tests, do: raise("no ExUnit tests registered by #{file}")
    end
  end
end
