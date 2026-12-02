Code.require_file("../../support/test.exs", __DIR__)
ExUnit.start()

defmodule LibTmux.CheckPackageTest do
  use ExUnit.Case, async: true

  alias LibTmux.ScriptTest

  @moduletag :slow
  @moduletag reason: "Builds small Hex archives with real Mix in temporary projects"

  @native_tables ~w(priv/tmux/support.json priv/tmux/capabilities.json
                    priv/tmux/settings.json priv/tmux/release-map.jsonl)
  @archive_files ~w(mix.exs CHANGELOG.md c_src/owned_io.c) ++ @native_tables

  setup do
    root = ScriptTest.scratch!()
    File.mkdir_p!(Path.join(root, "c_src"))
    File.write!(Path.join(root, "c_src/owned_io.c"), "int main(void) { return 0; }\n")
    File.mkdir_p!(Path.join(root, "priv/tmux"))
    Enum.each(@native_tables, &File.write!(Path.join(root, &1), "{}\n"))
    File.write!(Path.join(root, "CHANGELOG.md"), "# Changelog\n")
    %{root: root}
  end

  test "refuses unknown options before building", %{root: root} do
    project(root)
    assert {output, 1} = check(root, ["--wrong"])
    assert output =~ "usage: mix run scripts/check_package.exs [--examples]"
    refute output =~ "Building libtmux"
  end

  test "reports each missing build command before invoking it", %{root: root} do
    project(root)
    elixir = System.find_executable("elixir")
    mix = System.find_executable("mix")
    args = [mix, "run", "--no-start", "--no-compile", ScriptTest.script("check_package")]

    for missing <- ["mix", "elixir"] do
      path = ScriptTest.path_without!(root, missing)
      assert {message, 1} = ScriptTest.run(elixir, args, root, [{"PATH", path}])
      assert message =~ "#{missing} is required"
    end
  end

  test "reports the failed Hex build and its original diagnostic", %{root: root} do
    project(root, archive: :fail)
    assert {output, 1} = check(root)
    assert output =~ "Hex archive build failed with exit 1"
    assert output =~ "fixture refused archive creation"
  end

  test "reports unreadable archives and every required archive member", %{root: root} do
    project(root, archive: :fixture)
    File.write!(Path.join(root, "fixture.tar"), "not a tar archive")
    assert {output, 1} = check(root)
    assert output =~ "cannot read the Hex archive"

    for {entries, diagnostic} <- [
          {[{~c"metadata.config", ~s({<<"requirements">>, []}.)}],
           "Hex archive is missing contents.tar.gz"},
          {[{~c"contents.tar.gz", "unused"}], "Hex archive is missing metadata.config"}
        ] do
      archive(root, entries)
      assert {output, 1} = check(root)
      assert output =~ diagnostic
    end
  end

  test "reports invalid metadata, runtime dependencies and invalid payloads", %{root: root} do
    project(root, archive: :fixture)

    for {metadata, diagnostic} <- [
          {"{", "cannot read Hex archive metadata.config"},
          {~s({<<"requirements">>, [not_allowed]}.),
           "Hex archive must declare zero runtime dependencies"},
          {~s({<<"requirements">>, []}.), "cannot unpack Hex archive contents.tar.gz"}
        ] do
      archive(root, [{~c"metadata.config", metadata}, {~c"contents.tar.gz", "not gzip"}])
      assert {output, 1} = check(root)
      assert output =~ diagnostic
    end
  end

  test "a missing archive entry names the omitted file", %{root: root} do
    for missing <- ["c_src/owned_io.c", "CHANGELOG.md" | @native_tables] do
      project(root, files: List.delete(@archive_files, missing))
      assert {output, 1} = check(root)
      assert output =~ "packed package is missing #{missing}"
    end
  end

  test "maintainer scripts and generated helpers stay out of the archive", %{root: root} do
    for path <- ["scripts", "priv/native"] do
      File.mkdir_p!(Path.join(root, path))
      File.write!(Path.join([root, path, "fixture.txt"]), "fixture\n")
      project(root, files: [path | @archive_files])
      assert {output, 1} = check(root)
      assert output =~ "packed package contains #{path}"
    end
  end

  test "warns when a package compiles without enforcing its C prerequisite", %{root: root} do
    if :os.type() == {:unix, :linux} do
      project(root)
      assert {output, 1} = check(root)

      assert output =~
               "packed compile with a missing C compiler must fail with a C11 prerequisite message"
    end
  end

  test "reports compilation and consumption failures with their original diagnostics", %{
    root: root
  } do
    project(root, compile: :fail)
    assert {output, 1} = check(root)
    assert output =~ "packed compile failed with exit 1"
    assert output =~ "fixture refused compilation"

    project(root, compile: :pass)
    assert {output, 1} = check(root)
    assert output =~ "packed core consumer did not pass (exit 1)"
    assert output =~ "LibTmux.Error.__struct__/1 is undefined"
  end

  defp check(root, arguments \\ []) do
    ScriptTest.run(
      "mix",
      ["run", "--no-compile", "--no-start", ScriptTest.script("check_package") | arguments],
      root
    )
  end

  defp project(root, options \\ []) do
    files = Keyword.get(options, :files, @archive_files)
    archive = Keyword.get(options, :archive)
    compile = Keyword.get(options, :compile)

    {files, load_compiler, compilers} =
      if compile == :pass do
        task = "mix_tasks/compile.libtmux_io.ex"
        destination = Path.join(root, task)
        File.mkdir_p!(Path.dirname(destination))
        File.cp!(Path.expand("../../../" <> task, __DIR__), destination)

        {[task | files], "Code.require_file(#{inspect(task)}, __DIR__)",
         "compilers: [:libtmux_io | Mix.compilers()],"}
      else
        {files, "", ""}
      end

    aliases =
      [
        if(archive, do: ~s("hex.build": &fixture_archive/1)),
        if(compile == :fail, do: "compile: &fixture_compile/1")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    archive_handler =
      case archive do
        :fail ->
          ~s|defp fixture_archive(_arguments), do: Mix.raise("fixture refused archive creation")|

        :fixture ->
          ~s|defp fixture_archive(["--output", output]), do: File.cp!("fixture.tar", output)|

        nil ->
          ""
      end

    compile_handler =
      if compile == :fail do
        """
        defp fixture_compile(arguments) do
          if Path.basename(File.cwd!()) == "package" do
            if System.get_env("CC") == "missing-libtmux-c-compiler", do: Mix.raise("requires a C11 compiler")
            Mix.raise("fixture refused compilation")
          end
          Mix.Tasks.Compile.run(arguments)
        end
        """
      end

    File.write!(Path.join(root, "mix.exs"), """
    #{load_compiler}

    defmodule PackageFixture.MixProject do
      use Mix.Project

      def project do
        [app: :libtmux, version: "0.1.0", description: "Archive fixture", aliases: [#{aliases}],
         #{compilers}
         package: [files: #{inspect(files)}, licenses: ["MIT"], links: %{}]]
      end
      #{archive_handler}
      #{compile_handler}
    end
    """)
  end

  defp archive(root, entries) do
    path = Path.join(root, "fixture.tar")
    :ok = :erl_tar.create(String.to_charlist(path), entries, [])
  end
end
