defmodule Mix.Tasks.Compile.LibtmuxMcpStdio do
  @moduledoc false
  use Mix.Task.Compiler
  import Bitwise, only: [band: 2]

  @impl true
  def run(arguments) do
    if :os.type() == {:unix, :linux} do
      source = Path.expand("c_src/stdio_reader.c")
      output = Path.join(Mix.Project.compile_path(), "libtmux_mcp_reader")
      cc = System.get_env("CC", "cc")
      flags = ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror"]

      digest =
        :crypto.hash(:sha256, [
          File.read!(source),
          cc,
          flags,
          :erlang.system_info(:system_architecture)
        ])

      stamp = Path.join(Mix.Project.manifest_path(), "compile.libtmux_mcp_stdio")

      if "--force" not in arguments and File.read(stamp) == {:ok, digest} and executable?(output) do
        {:noop, []}
      else
        compiler = System.find_executable(cc) || Mix.raise("libtmux_mcp requires a C11 compiler")
        File.mkdir_p!(Path.dirname(output))
        File.mkdir_p!(Path.dirname(stamp))
        temporary = output <> ".#{System.pid()}"

        try do
          case System.cmd(compiler, flags ++ ["-o", temporary, source], stderr_to_stdout: true) do
            {_, 0} ->
              File.chmod!(temporary, 0o755)
              File.rm_rf!(stamp)
              File.rename!(temporary, output)
              File.write!(stamp, digest)
              {:ok, []}

            {diagnostics, status} ->
              Mix.raise("MCP STDIO reader compilation failed (#{status})\n#{diagnostics}")
          end
        after
          File.rm(temporary)
        end
      end
    else
      {:noop, []}
    end
  end

  defp executable?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o777) == 0o755,
      File.lstat(path)
    )
  end
end
