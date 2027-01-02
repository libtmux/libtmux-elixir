defmodule LibTmux.CapabilityManifestTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Action, Capabilities, Program, Ref}
  alias LibTmux.Control.{Bootstrap, Qualification}

  @root Path.expand("..", __DIR__)
  @registry JSON.decode!(File.read!(Path.join(@root, "priv/tmux/capabilities.json")))
  @support JSON.decode!(File.read!(Path.join(@root, "priv/tmux/support.json")))

  # Regenerate the manifest with `mix run scripts/generate_capabilities.exs`.
  test "the published manifest is what the claims table produces" do
    published = JSON.decode!(File.read!(Path.join(@root, "capabilities.json")))
    assert published == Capabilities.manifest()
  end

  test "the manifest has the shared shape and names documented public APIs" do
    manifest = Capabilities.manifest()

    assert Map.drop(manifest, ["capabilities"]) == %{
             "schema" => "libtmux-capabilities/1",
             "port" => "elixir",
             "floor" => %{"minimum" => @support["tmux_minimum"]},
             "workarounds" => []
           }

    assert Enum.map(manifest["capabilities"], & &1["id"]) ==
             ~w(control-mode program-argv program-owned)

    for entry <- manifest["capabilities"] do
      assert Enum.sort(Map.keys(entry)) ==
               ~w(apis commands error handling id name since summary)

      assert entry["id"] =~ ~r/\A[a-z][a-z0-9]*(-[a-z0-9]+)*\z/
      assert {:ok, _release} = Capabilities.parse_release(entry["since"])
      assert entry["handling"] == "refuse"
      error = Module.concat([entry["error"]])
      assert Code.ensure_loaded?(error) and function_exported?(error, :exception, 1)
      assert entry["apis"] != []

      for api <- entry["apis"] do
        assert documented?(api), "#{api} is not a documented public function"
      end

      for command <- entry["commands"] do
        assert %{"command" => name, "flags" => flags} = command
        assert name =~ ~r/\A[a-z]+(-[a-z]+)*\z/
        assert flags != [] and Enum.all?(flags, &(&1 =~ ~r/\A-[A-Za-z]\z/))
      end
    end
  end

  test "each gate admits the registry releases from its claim's first" do
    program = admitted(&(Program.require_release(&1) == :ok))
    assert program == ~w(3.8 3.8a 3.8b)
    assert program == from("program-owned")
    assert program == from("program-argv")

    control = admitted(&Capabilities.fixed_release?(release(&1)))
    assert control == ~w(3.7 3.7a 3.7b 3.7c 3.8 3.8a 3.8b)
    assert control == from("control-mode")
    assert Qualification.since() == Capabilities.claim("control-mode")["since"]
  end

  test "the program gate names the unmet claims, both releases and a remedy" do
    for observed <- ~w(3.3 3.7c) do
      assert {:error, %LibTmux.Error{} = error} = Program.require_release(observed)
      assert error.kind == :unsupported_program_profile
      assert {error.phase, error.certainty} == {:validation, :no_write}

      assert error.details == %{
               claims: ~w(program-argv program-owned),
               observed: observed,
               required: "3.8",
               remedy: "Use tmux 3.8, or a newer release that capability discovery accepts."
             }
    end
  end

  test "the program claim needs the newest release among its primitives" do
    claim = Capabilities.claim("program-owned")
    assert Program.required_primitives() == claim["primitives"]
    primitives = Map.new(@registry["features"], &{&1["id"], &1})

    newest =
      claim["primitives"]
      |> Enum.map(&release(primitives[&1]["since"]))
      |> Enum.max()

    assert newest == release(claim["since"])
  end

  # The functions the argv claim lists are owned-program functions, so the
  # claim cannot read as supported on a release that refuses them.
  test "the argv claim needs the release of the functions it lists" do
    argv = Capabilities.claim("program-argv")
    owned = Capabilities.claim("program-owned")
    assert argv["apis"] == ~w(LibTmux.Program.start/4 LibTmux.Program.run/4)
    assert argv["apis"] -- owned["apis"] == []
    assert argv["primitives"] -- owned["primitives"] == []
    assert argv["since"] == owned["since"]
  end

  test "a program split sends only the flags its claims publish" do
    {:ok, target} = Ref.new(:pane, "%0", "instance")
    command = {:argv, ["/bin/true", "argument"]}

    for axis <- [:vertical, :horizontal], size <- [nil, {:cells, 10}, {:percent, 50}] do
      options = [axis: axis, size: size, command: command]
      {:ok, split} = Action.split_with_process(target, "1", options)
      assert split.name == "split-window"

      sent =
        split.args
        |> Enum.take_while(&(&1 != "--"))
        |> Enum.filter(&(&1 =~ ~r/\A-[A-Za-z]\z/))

      for id <- ~w(program-argv program-owned) do
        [published] =
          for %{"command" => "split-window", "flags" => flags} <- commands(id), do: flags

        assert {id, sent -- published} == {id, []}
      end
    end
  end

  test "a control client attaches with the command its claim names" do
    assert [%{"command" => command, "flags" => flags}] =
             Capabilities.claim("control-mode")["commands"]

    arguments = Bootstrap.pinned_arguments("/tmp/socket", "$0")
    assert Enum.all?([command | flags], &(&1 in arguments))
  end

  defp commands(id),
    do: Enum.find(Capabilities.manifest()["capabilities"], &(&1["id"] == id))["commands"]

  # The registry releases a gate passes, oldest first.
  defp admitted(gate),
    do: @registry["profiles"] |> Map.keys() |> Enum.filter(gate) |> Enum.sort_by(&release/1)

  # The registry releases from a claim's first, by the table alone.
  defp from(id) do
    first = release(Capabilities.claim(id)["since"])
    admitted(&(release(&1) >= first))
  end

  defp release(version) do
    {:ok, release} = Capabilities.parse_release(version)
    release
  end

  defp documented?(api) do
    [_, module, name, arity] = Regex.run(~r/\A(.+)\.([^.\/]+)\/(\d+)\z/, api)
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Module.concat([module]))

    Enum.any?(docs, fn {{kind, function, count}, _, _, doc, _} ->
      kind == :function and Atom.to_string(function) == name and
        Integer.to_string(count) == arity and is_map(doc)
    end)
  end
end
