defmodule LibTmux.Test.TmuxPath do
  @moduledoc false
  # Examples find tmux on PATH. A test names the tmux under test by putting a
  # link called `tmux` first on PATH, and gives the program a TMPDIR of its own
  # so the test can prove the program left nothing behind.

  alias LibTmux.Test.SandboxGuard

  @doc """
  The tmux the suite qualifies: `LIBTMUX_TEST_TMUX`, else `LIBTMUX_TMUX`, else
  the one on `PATH`.
  """
  def executable(env \\ System.get_env(), find_executable \\ &System.find_executable/1) do
    available(env, find_executable) ||
      raise "real tmux tests require an explicit tmux binary or tmux on PATH"
  end

  @doc false
  def available(env \\ System.get_env(), find_executable \\ &System.find_executable/1) do
    non_blank(env["LIBTMUX_TEST_TMUX"]) ||
      non_blank(env["LIBTMUX_TMUX"]) ||
      find_executable.("tmux")
  end

  @doc "Removes inherited tmux and `LIBTMUX_SOCKET*` selectors from `env`."
  def clean_env(env \\ System.get_env()) do
    Map.drop(env, SandboxGuard.inherited(env))
  end

  @doc "A private directory under `parent`, mode 700, named for the caller."
  def private_directory(parent, name) do
    path = Path.join(parent, "#{name}-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    path
  end

  @doc """
  The environment for a program that must find `executable` as `tmux`.

  Links it into `bin_directory` and puts that first on PATH. Inherited tmux and
  `LIBTMUX_SOCKET*` selectors are removed and TMPDIR is `tmp_directory`.
  """
  def environment(executable, bin_directory, tmp_directory, env \\ System.get_env()) do
    File.mkdir_p!(bin_directory)
    link = Path.join(bin_directory, "tmux")
    File.rm(link)
    File.ln_s!(executable, link)

    env
    |> clean_env()
    |> Map.put("PATH", bin_directory <> ":" <> Map.get(env, "PATH", ""))
    |> Map.put("TMPDIR", tmp_directory)
  end

  # Test selection only. Control verifies the daemon and any supplied digest
  # again through its public entry point before the positive retirement cases.
  def borrowed_control_skip do
    with nil <- backport_sha256(),
         binary when is_binary(binary) <- available(),
         {"tmux " <> version, 0} <- System.cmd(binary, ["-V"]),
         false <- upstream_cleanup?(String.trim(version)) do
      "borrowed retirement requires tmux 3.7 or a qualified backport"
    else
      _ -> false
    end
  end

  # Independent expectations for the upstream releases in the test matrix.
  def upstream_cleanup?(version), do: version in ~w(3.7 3.7a 3.7b 3.7c 3.8)

  def backport_sha256, do: System.get_env("LIBTMUX_TEST_CONTROL_BACKPORT_SHA256")

  defp non_blank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp non_blank(_value), do: nil
end
