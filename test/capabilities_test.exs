defmodule LibTmux.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Control, Error, ReleaseMap, Server}

  @registry LibTmux.Capabilities
  @profiles JSON.decode!(File.read!(Path.expand("../priv/tmux/capabilities.json", __DIR__)))[
              "profiles"
            ]
  @context %{server_instance: "test-observation", source: :one_shot, epoch: nil}

  test "named native prerequisites have source-backed decisions" do
    assert Code.ensure_loaded?(@registry), "the named capability registry is missing"

    for version <- ~w(3.8 3.8a 3.8b) do
      assert {:ok, report} = apply(@registry, :from_observation, [version, @context])

      for id <- ~w(event-wait event-wait-claim format-argument-quote capture-trim-blank-cells) do
        assert {:ok, decision} = apply(@registry, :status, [report, id])
        assert decision.supported
        assert decision.scope == :tmux_primitive
        assert decision.handling == :refuse
        assert decision.source =~ "https://github.com/tmux/tmux/blob/"
        assert {:ok, ^decision} = apply(@registry, :require, [report, id])
      end
    end
  end

  test "the registry and the release map pin the same releases and commits" do
    pins =
      for release <- ReleaseMap.releases(), into: %{} do
        {:ok, %{commit: commit}} = ReleaseMap.lookup(release, {:command, "list-commands"})
        {release, commit}
      end

    assert @profiles == pins
  end

  test "the capabilities guide lists every release the registry knows" do
    guide = File.read!(Path.expand("../docs/capabilities.md", __DIR__))
    [_, rest] = String.split(guide, "### Known releases\n")
    [section | _] = String.split(rest, "\n## ")
    listed = ~r/\d+\.\d+[a-z]?/ |> Regex.scan(section) |> List.flatten()
    assert Enum.sort(listed) == Enum.sort(Map.keys(@profiles))
  end

  @tag :capability_release
  test "the owned pane prerequisites are individually discoverable" do
    assert {:ok, report} = LibTmux.Capabilities.from_observation("3.3", @context)

    for {id, native} <- [
          {"pane-split-with-id", "split-window"},
          {"pane-retain-on-exit", "set-option"},
          {"pane-identity-formats", "display-message"},
          {"pane-screen-capture", "capture-pane"},
          {"pane-literal-keys", "send-keys"},
          {"pane-kill", "kill-pane"}
        ] do
      assert {:ok, %{since: "3.3", commands: [%{"name" => ^native}]}} =
               LibTmux.Capabilities.require(report, id)
    end
  end

  @tag :capability_release
  test "release patches do not promote a feature across its minor boundary" do
    assert Code.ensure_loaded?(@registry), "the named capability registry is missing"

    for {version, quote?, capture?} <- [
          {"3.3", false, false},
          {"3.3a", false, false},
          {"3.4", false, true},
          {"3.6b", false, true},
          {"3.7", true, true},
          {"3.7c", true, true}
        ] do
      assert {:ok, report} = apply(@registry, :from_observation, [version, @context])
      assert apply(@registry, :supports?, [report, "format-argument-quote"]) == quote?
      assert apply(@registry, :supports?, [report, "capture-trim-blank-cells"]) == capture?
      refute apply(@registry, :supports?, [report, "event-wait"])

      assert {:error, %Error{kind: :unsupported_feature, certainty: :no_write}} =
               apply(@registry, :require, [report, "event-wait"])
    end

    for version <- ~w(3.8-rc2 next-3.9 4.0 3.3b) do
      assert {:error,
              %Error{kind: :unsupported_version, details: %{observed: ^version, minimum: "3.3"}}} =
               apply(@registry, :from_observation, [version, @context])
    end
  end

  test "unknown feature IDs and altered report decisions cannot grant support" do
    assert Code.ensure_loaded?(@registry), "the named capability registry is missing"
    assert {:ok, report} = apply(@registry, :from_observation, ["3.3", @context])
    altered = %{report | features: Map.put(report.features, "event-wait", %{supported: true})}

    assert {:error, %Error{kind: :unsupported_feature, certainty: :no_write}} =
             apply(@registry, :require, [altered, "event-wait"])

    assert {:error, %Error{kind: :unknown_feature, certainty: :no_write}} =
             apply(@registry, :status, [report, "missing-feature"])

    refute apply(@registry, :supports?, [report, "missing-feature"])
  end

  test "public observation validates a timeout before starting a client" do
    assert Code.ensure_loaded?(Server)
    assert Code.ensure_loaded?(Control)
    assert function_exported?(Server, :capabilities, 2), "Server capability discovery is missing"

    assert function_exported?(Control, :capabilities, 2),
           "Control capability discovery is missing"

    server =
      Server.new(executable: "/nonexistent/capability-client", socket: "/nonexistent/socket")

    assert_raise ArgumentError, fn ->
      apply(Server, :capabilities, [server, [timeout: 0]])
    end
  end

  @tag :tmp_dir
  test "assess_pane_exit classifies release, linked, full-path, static, missing, and timeout", %{
    tmp_dir: dir
  } do
    alias LibTmux.{Capabilities, Deadline}

    {:ok, r34} = Capabilities.parse_release("3.4")
    {:ok, r36} = Capabilities.parse_release("3.6")

    assert {:ok, %{state: :qualified, since: "3.6", evidence: :upstream_release}} =
             Capabilities.assess_pane_exit(r36, Path.join(dir, "unused"), Deadline.new(1000))

    assert {:ok, %{state: :unverified, since: "3.6", evidence: :unreadable_executable}} =
             Capabilities.assess_pane_exit(r34, Path.join(dir, "missing"), Deadline.new(1000))

    unlinked = write_elf64(dir, "unlinked", ["libc.so.6"], true)
    linked = write_elf64(dir, "linked", ["libc.so.6", "libutempter.so.0"], true)
    full_path = write_elf64(dir, "full-path", ["/usr/lib/libutempter.so.0"], true)
    static_pie = write_elf64(dir, "static-pie", [], false)

    assert {:ok, %{state: :qualified, since: "3.6", evidence: :unlinked_build}} =
             Capabilities.assess_pane_exit(r34, unlinked, Deadline.new(1000))

    assert {:ok, %{state: :unverified, since: "3.6", evidence: :utempter_linked}} =
             Capabilities.assess_pane_exit(r34, linked, Deadline.new(1000))

    assert {:ok, %{state: :unverified, since: "3.6", evidence: :utempter_linked}} =
             Capabilities.assess_pane_exit(r34, full_path, Deadline.new(1000))

    assert {:ok, %{state: :unverified, since: "3.6", evidence: :static_executable}} =
             Capabilities.assess_pane_exit(r34, static_pie, Deadline.new(1000))

    expired = %Deadline{expires_at: System.monotonic_time(:millisecond) - 1}

    assert {:error, %Error{kind: :timeout, phase: :capabilities}} =
             Capabilities.assess_pane_exit(r34, unlinked, expired)
  end

  test "from_observation preserves pane_exit_reporting context" do
    decision = %{state: :unverified, since: "3.6", evidence: :utempter_linked}
    context = Map.put(@context, :pane_exit_reporting, decision)

    assert {:ok, report} = LibTmux.Capabilities.from_observation("3.4", context)
    assert report.pane_exit_reporting == decision

    assert {:ok, control} =
             LibTmux.Capabilities.from_observation("3.8", %{@context | source: :control})

    assert control.pane_exit_reporting == nil
  end

  defp write_elf64(dir, name, libs, include_interp?) do
    {strtab, offsets} =
      Enum.reduce(libs, {<<0>>, []}, fn lib, {table, acc} ->
        {table <> lib <> <<0>>, [byte_size(table) | acc]}
      end)

    offsets = Enum.reverse(offsets)

    dyn =
      ([{5, 0x400000}, {10, byte_size(strtab)}] ++ Enum.map(offsets, &{1, &1}) ++ [{0, 0}])
      |> Enum.map(fn {tag, val} -> <<tag::little-64, val::little-64>> end)
      |> IO.iodata_to_binary()

    phnum = if include_interp?, do: 3, else: 2
    dyn_offset = 64 + phnum * 56
    strtab_offset = dyn_offset + byte_size(dyn)

    ehdr =
      <<0x7F, "ELF", 2, 1, 1, 0, 0, 0::56, 2::little-16, 183::little-16, 1::little-32,
        0::little-64, 64::little-64, 0::little-64, 0::little-32, 64::little-16, 56::little-16,
        phnum::little-16, 0::little-16, 0::little-16, 0::little-16>>

    phdr = fn type, offset, vaddr, filesz ->
      <<type::little-32, 4::little-32, offset::little-64, vaddr::little-64, vaddr::little-64,
        filesz::little-64, filesz::little-64, 1::little-64>>
    end

    interp = if include_interp?, do: phdr.(3, 0, 0, 0), else: <<>>

    bytes = [
      ehdr,
      interp,
      phdr.(1, strtab_offset, 0x400000, byte_size(strtab)),
      phdr.(2, dyn_offset, 0, byte_size(dyn)),
      dyn,
      strtab
    ]

    path = Path.join(dir, name)
    File.write!(path, IO.iodata_to_binary(bytes))
    path
  end
end
