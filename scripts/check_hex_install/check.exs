defmodule LibTmux.HexInstallCheck do
  @moduledoc false

  # Mix installs these modules in the isolated consumer before they are used.
  @compile {:no_warn_undefined, [LibTmux.Ref, LibTmux.Transport.OneShot]}

  def main(arguments) do
    version =
      case arguments do
        [version] -> version
        _ -> raise ArgumentError, "usage: elixir scripts/check_hex_install.exs VERSION"
      end

    if Version.parse(version) == :error, do: raise(ArgumentError, "expected a Semantic Version")

    root =
      Path.join(
        System.tmp_dir!(),
        "libtmux-hex-install-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(root)

    try do
      System.put_env("MIX_INSTALL_DIR", root)
      Mix.install([{:libtmux, "== " <> version}], force: true)

      installed_version = Application.spec(:libtmux, :vsn) |> to_string()

      unless version == installed_version,
        do: raise("Hex installed libtmux #{installed_version}, expected #{version}")

      installed = :code.which(LibTmux.Ref) |> to_string() |> Path.expand()

      unless String.starts_with?(installed, Path.expand(root) <> "/"),
        do: raise("libtmux was loaded outside the isolated Hex install")

      {:ok, pane} = LibTmux.Ref.new(:pane, "%7", "hex-install")
      :ok = LibTmux.Ref.validate(pane, "hex-install")

      {:ok, %{stdout: "hex core\n", exit_status: 0, cleanup: :retired}} =
        LibTmux.Transport.OneShot.run("/bin/echo", ["hex core"], max_total_bytes: 9)

      IO.puts("PASS: Hex libtmux #{version} imported and executed outside the checkout")
    after
      File.rm_rf!(root)
    end
  end
end
