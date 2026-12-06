defmodule LibTmux.PackageCheck do
  @moduledoc false

  # The native example check is loaded only for --examples.
  @compile {:no_warn_undefined, LibTmux.ExampleCheck}

  def main(arguments) do
    examples? =
      case arguments do
        [] -> false
        ["--examples"] -> true
        _ -> raise ArgumentError, "usage: mix run scripts/check_package.exs [--examples]"
      end

    example_check =
      if examples? do
        LibTmux.Script.require!("../check_examples/check.exs", __DIR__)
        LibTmux.ExampleCheck
      end

    if example_check, do: example_check.executable()

    root =
      Path.join(
        System.tmp_dir!(),
        "libtmux-consumer-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(root)

    try do
      archive = Path.join(root, "libtmux.tar")
      mix = System.find_executable("mix") || raise "mix is required"
      elixir = System.find_executable("elixir") || raise "elixir is required"
      ebin = "_build/prod/lib/libtmux/ebin"

      {build_output, status} =
        System.cmd(mix, ["hex.build", "--output", archive], stderr_to_stdout: true)

      if status != 0, do: raise("Hex archive build failed with exit #{status}\n#{build_output}")
      IO.write(build_output)

      entries =
        case :erl_tar.extract(String.to_charlist(archive), [:memory]) do
          {:ok, entries} -> Map.new(entries)
          {:error, reason} -> raise "cannot read the Hex archive #{archive}\n#{inspect(reason)}"
        end

      contents =
        Map.get(entries, ~c"contents.tar.gz") || raise "Hex archive is missing contents.tar.gz"

      metadata =
        Map.get(entries, ~c"metadata.config") || raise "Hex archive is missing metadata.config"

      metadata_path = Path.join(root, "metadata.config")
      File.write!(metadata_path, metadata)

      case :file.consult(String.to_charlist(metadata_path)) do
        {:ok, metadata_terms} ->
          unless List.keyfind(metadata_terms, "requirements", 0) == {"requirements", []},
            do: raise("Hex archive must declare zero runtime dependencies")

        {:error, reason} ->
          raise "cannot read Hex archive metadata.config\n#{inspect(reason)}"
      end

      package = Path.join(root, "package")
      consumer = Path.join(root, "consumer")
      File.mkdir!(package)
      File.mkdir!(consumer)

      case :erl_tar.extract({:binary, contents}, [
             :compressed,
             {:cwd, String.to_charlist(package)}
           ]) do
        :ok -> :ok
        {:error, reason} -> raise "cannot unpack Hex archive contents.tar.gz\n#{inspect(reason)}"
      end

      for path <-
            ~w(c_src/owned_io.c CHANGELOG.md priv/tmux/support.json priv/tmux/capabilities.json priv/tmux/settings.json priv/tmux/release-map.jsonl) do
        unless File.regular?(Path.join(package, path)),
          do: raise("packed package is missing #{path}")
      end

      for path <- ["priv/native", "scripts"] do
        if File.exists?(Path.join(package, path)), do: raise("packed package contains #{path}")
      end

      if :os.type() == {:unix, :linux} do
        {missing_output, missing_status} =
          System.cmd(mix, ["compile"],
            cd: package,
            env: [{"MIX_ENV", "prod"}, {"CC", "missing-libtmux-c-compiler"}],
            stderr_to_stdout: true
          )

        unless missing_status != 0 and missing_output =~ "requires a C11 compiler" do
          raise "packed compile with a missing C compiler must fail with a C11 prerequisite message\n#{missing_output}"
        end
      end

      {compile_output, status} =
        System.cmd(mix, ["compile", "--warnings-as-errors"],
          cd: package,
          env: [{"MIX_ENV", "prod"}],
          stderr_to_stdout: true
        )

      if status != 0, do: raise("packed compile failed with exit #{status}\n#{compile_output}")
      IO.write(compile_output)

      if :os.type() == {:unix, :linux} do
        helper = Path.join([package, ebin, "libtmux_io"])
        File.chmod!(helper, 0o644)

        for extra <- [[], ["--force"]] do
          %{inode: previous_inode} = File.lstat!(helper)

          {output, status} =
            System.cmd(mix, ["compile", "--warnings-as-errors" | extra],
              cd: package,
              env: [{"MIX_ENV", "prod"}],
              stderr_to_stdout: true
            )

          if status != 0, do: raise("packed helper rebuild exited #{status}\n#{output}")
          %File.Stat{type: :regular, mode: mode, inode: inode} = File.lstat!(helper)
          0o755 = Bitwise.band(mode, 0o777)
          if inode == previous_inode, do: raise("packed compile reused the native helper")
        end

        false = File.exists?(Path.join(package, "priv/native"))
      end

      code = ~S"""
      {:ok, _} = Application.ensure_all_started(:libtmux)
      {:ok, ref} = LibTmux.Ref.new(:pane, "%7", "packed-instance")
      :ok = LibTmux.Ref.validate(ref, "packed-instance")
      {:error, %LibTmux.Error{kind: :stale_target}} = LibTmux.Ref.validate(ref, "other-instance")
      remaining = LibTmux.Deadline.new(1000) |> LibTmux.Deadline.remaining()
      true = remaining in 1..1000
      command = LibTmux.Command.new("display-message", ["-p", "hello;"])
      ["display-message", "-p", "hello\\;"] = LibTmux.Command.argv(command)
      true = is_binary(LibTmux.Command.render(command))
      {:ok, "hello\n"} = LibTmux.Codec.decode_field("hello\n\n", :string)
      {:ok, "hello\n"} = LibTmux.Codec.decode_field("v1:hello\\012\n", :string, encoding: :escaped_v1)
      true = String.starts_with?(LibTmux.Format.field("pane_title"), "v1:")
      report = %LibTmux.Capabilities{
        daemon_version: "3.3", server_instance: "packed-observation", source: :one_shot,
        features: %{}
      }
      {:ok, %{scope: :tmux_primitive, since: "3.8"}} = LibTmux.Capabilities.status(report, "event-wait")
      {:error, %LibTmux.Error{kind: :unsupported_feature, certainty: :no_write}} =
        LibTmux.Capabilities.require(report, "event-wait")
      false = LibTmux.Capabilities.supports?(report, "event-wait")
      true = is_binary(LibTmux.Format.literal(~S"#{pid}"))
      {:ok, [{:reply, :ok, {1, 2, 1}, ["hello"]}], parser} =
        LibTmux.Protocol.feed(LibTmux.Protocol.new(), "%begin 1 2 1\nhello\n%end 1 2 1\n")
      :ok = LibTmux.Protocol.finish(parser)
      {:ok, snapshot} = LibTmux.Snapshot.new(
        %{session: [%{id: "$0", name: "packed", attached_count: 2}]},
        server_instance: "packed-instance", captured_from: 1, captured_until: 2,
        fields: %{session: [:id, :name, :attached_count]}, complete: [:session]
      )
      [%LibTmux.Session{attached: true, attached_count: 2}] =
        LibTmux.Snapshot.items(snapshot, LibTmux.Session)
      sessions = LibTmux.Snapshot.sessions(snapshot)
      filter = LibTmux.Filter.new!(LibTmux.Session, attached: true, name: [starts_with: "pack"])
      {:ok, ^filter} = LibTmux.Filter.from_json(LibTmux.Session, JSON.encode!(LibTmux.Filter.to_wire(filter)))
      {:ok, %LibTmux.Session{id: "$0"}} = LibTmux.Selection.one(sessions, filter)
      ["$0"] = for session <- LibTmux.Selection.where(sessions, filter), do: session.id
      server = LibTmux.Server.new(executable: "/unused/tmux", socket: "/unused/socket", cwd: "/", env: %{})
      %{id: LibTmux.Control, type: :supervisor, start: {module, function, arguments}} =
        LibTmux.Control.child_spec(server: server, session: {:existing, "$0"}, lane: :host_qualified)
      true = Code.ensure_loaded?(module)
      true = function_exported?(module, function, length(arguments))
      if :os.type() == {:unix, :linux} do
        {:ok, %{stdout: "packed\n", stderr: "", exit_status: 0, cleanup: :retired}} =
          LibTmux.Transport.OneShot.run("/bin/echo", ["packed"], max_total_bytes: 7)
      else
        {:error, %LibTmux.Error{kind: :unsupported_platform}} =
          LibTmux.Transport.OneShot.run("/bin/echo", ["packed"])
      end
      IO.puts("packed core consumer: ok")
      """

      result =
        System.cmd(
          elixir,
          ["-pa", Path.join(package, ebin), "-e", code],
          cd: consumer,
          stderr_to_stdout: true
        )

      unless result == {"packed core consumer: ok\n", 0} do
        {output, status} = result
        raise "packed core consumer did not pass (exit #{status})\n#{output}"
      end

      IO.puts("PASS: packed core imported outside the checkout; no Hex runtime dependencies")

      if example_check, do: example_check.run(package, consumer, mix, elixir)
    after
      File.rm_rf!(root)
    end
  end
end
