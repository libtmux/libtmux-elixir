defmodule LibTmux.ScriptTest do
  @moduledoc false

  @root Path.expand("../..", __DIR__)

  def scratch! do
    name = "ltx-script-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    root = Path.join(System.tmp_dir!(), name)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  def run(command, arguments, cwd \\ @root, env \\ []) do
    System.cmd(command, arguments,
      cd: cwd,
      env: Enum.into(env, %{"MIX_ENV" => "prod", "HEX_OFFLINE" => "1"}) |> Map.to_list(),
      stderr_to_stdout: true
    )
  end

  def copy_script!(root, name) do
    scripts = Path.join(root, "scripts")
    File.mkdir_p!(Path.join(scripts, name))
    File.cp_r!(Path.join(@root, "scripts/support"), Path.join(scripts, "support"))

    for source <- Path.wildcard(Path.join(@root, "scripts/#{name}/*.exs")) do
      File.cp!(source, Path.join([scripts, name, Path.basename(source)]))
    end

    if File.regular?(script(name)) do
      entry = Path.join(scripts, "#{name}.exs")
      File.cp!(script(name), entry)
      entry
    else
      Path.join([scripts, name, "#{name}.exs"])
    end
  end

  def script(name), do: Path.join(@root, "scripts/#{name}.exs")

  def path_without!(root, omitted) do
    directory = Path.join(root, "tools-without-#{omitted}")
    File.mkdir!(directory)

    for tool <- ~w(elixir mix erl cc as ld dirname basename readlink uname sed),
        tool != omitted,
        path = System.find_executable(tool),
        path != nil do
      File.ln_s!(path, Path.join(directory, tool))
    end

    directory
  end
end
