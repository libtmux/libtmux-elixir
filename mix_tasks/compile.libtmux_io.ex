defmodule Mix.Tasks.Compile.LibtmuxIo do
  @moduledoc false
  use Mix.Task.Compiler
  import Bitwise, only: [band: 2]

  @supported_os [:linux, :darwin, :freebsd, :openbsd, :netbsd]

  @impl true
  def run(arguments) do
    case :os.type() do
      {:unix, os} when os in @supported_os ->
        compile(arguments)

      _ ->
        {:noop, []}
    end
  end

  defp compile(arguments) do
    source = Path.expand("c_src/owned_io.c")

    # Mix may symlink priv to the source. Releases copy ebin executables with their mode.
    executable = Path.join(Mix.Project.compile_path(), "libtmux_io")
    stamp = Path.join(Mix.Project.manifest_path(), "compile.libtmux_io")
    architecture = to_string(:erlang.system_info(:system_architecture))
    compiler = System.get_env("CC", "cc")
    flags = ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror"]

    digest =
      :crypto.hash(:sha256, [File.read!(source), architecture, compiler, flags])
      |> Base.encode16()

    if "--force" not in arguments and File.read(stamp) == {:ok, digest} and
         match?(
           {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o7777) == 0o755,
           File.lstat(executable)
         ) do
      {:noop, []}
    else
      cc =
        System.find_executable(compiler) ||
          Mix.raise(
            "libtmux requires a C11 compiler to build its native I/O helper; install cc or set CC to one executable"
          )

      File.mkdir_p!(Path.dirname(executable))
      File.mkdir_p!(Path.dirname(stamp))
      temporary = executable <> ".#{System.pid()}"

      try do
        case System.cmd(cc, flags ++ ["-o", temporary, source], stderr_to_stdout: true) do
          {_output, 0} ->
            File.chmod!(temporary, 0o755)
            # Invalidate the old stamp before publishing a different executable.
            File.rm_rf!(stamp)
            File.rename!(temporary, executable)
            File.write!(stamp, digest)
            {:ok, []}

          {output, status} ->
            Mix.raise("libtmux I/O helper compilation failed (#{status}):\n#{output}")
        end
      after
        File.rm(temporary)
      end
    end
  end
end
