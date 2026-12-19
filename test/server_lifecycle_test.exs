defmodule LibTmux.ServerLifecycleTest do
  use ExUnit.Case, async: true

  alias LibTmux.{Error, Server}

  defp refused(options) do
    assert {:error, %Error{kind: :invalid_command, phase: :validation, certainty: :no_write} = e} =
             Server.start(options)

    e
  end

  test "start needs an absolute executable when provided" do
    assert %Error{path: [:options, :executable]} = refused(executable: "tmux")
    assert %Error{path: [:options, :executable]} = refused(executable: 7)
  end

  test "start resolves default executable via PATH and refuses missing tmux" do
    original = System.get_env("PATH")

    try do
      System.put_env("PATH", "")
      assert %Error{path: [:options, :executable]} = refused([])
      assert %Error{path: [:options, :executable]} = refused(executable: nil)

      assert_raise ArgumentError, ~r/tmux executable not found on PATH/, fn ->
        Server.new()
      end
    after
      if original, do: System.put_env("PATH", original), else: System.delete_env("PATH")
    end
  end

  test "start and new validate :env_policy" do
    assert %Error{path: [:options, :env_policy]} =
             refused(executable: "/bin/true", env_policy: :all)

    assert_raise ArgumentError, ~r/:env_policy/, fn ->
      Server.new(executable: "/bin/true", env_policy: :all)
    end
  end

  test "new with env_policy: :minimal scrubs host secrets and merges :env" do
    secret_key = "LIBTMUX_TEST_SECRET_TOKEN"
    lc_secret_key = "LC_API_KEY"
    original_secret = System.get_env(secret_key)
    original_lc_secret = System.get_env(lc_secret_key)

    try do
      System.put_env(secret_key, "top-secret-value")
      System.put_env(lc_secret_key, "lc-secret-value")
      minimal = Server.new(executable: "/bin/true", env_policy: :minimal)
      refute Map.has_key?(minimal.env, secret_key)
      refute Map.has_key?(minimal.env, lc_secret_key)
      refute Map.has_key?(minimal.env, "TMUX")
      refute Map.has_key?(minimal.env, "TMUX_PANE")
      refute Map.has_key?(minimal.env, "LIBTMUX_SOCKET")
      refute Map.has_key?(minimal.env, "LIBTMUX_SOCKET_PATH")

      assert_raise ArgumentError, ~r/:env/, fn ->
        Server.new(executable: "/bin/true", env_policy: :minimal, env: :bad)
      end

      overlaid =
        Server.new(executable: "/bin/true", env_policy: :minimal, env: %{"EXTRA" => "kept"})

      refute Map.has_key?(overlaid.env, secret_key)
      assert overlaid.env["EXTRA"] == "kept"

      inherited = Server.new(executable: "/bin/true", env_policy: :inherit)
      assert inherited.env[secret_key] == "top-secret-value"
    after
      if original_secret,
        do: System.put_env(secret_key, original_secret),
        else: System.delete_env(secret_key)

      if original_lc_secret,
        do: System.put_env(lc_secret_key, original_lc_secret),
        else: System.delete_env(lc_secret_key)
    end
  end

  test "start refuses a root that is not an existing absolute directory" do
    assert %Error{path: [:options, :root]} = refused(executable: "/bin/true", root: "relative")

    assert %Error{path: [:options, :root]} =
             refused(executable: "/bin/true", root: "/does/not/exist")
  end

  test "start refuses a root whose socket path would not fit sun_path" do
    root = Path.join(System.tmp_dir!(), String.duplicate("d", 100))
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    assert %Error{path: [:options, :root], details: %{reason: reason}} =
             refused(executable: "/bin/true", root: root)

    assert reason =~ "sun_path"
  end

  test "start refuses unknown and malformed options" do
    assert %Error{path: [:options, :shell]} = refused(executable: "/bin/true", shell: "sh")

    assert %Error{path: [:options, :config_file]} =
             refused(executable: "/bin/true", config_file: "tmux.conf")

    assert %Error{path: [:options, :env]} = refused(executable: "/bin/true", env: [{"A", "b"}])
    assert %Error{path: [:options, :timeout]} = refused(executable: "/bin/true", timeout: 0)
    assert %Error{path: [:options, :timeout]} = refused(executable: "/bin/true", timeout: 600_001)
  end

  test "stop refuses a server that start did not create" do
    server = Server.new(executable: "/bin/true", socket: "/tmp/not-owned.sock")

    assert {:error, %Error{kind: :not_owned, phase: :validation, certainty: :no_write}} =
             Server.stop(server)
  end

  test "with_owned raises the start error and never calls the function" do
    parent = self()

    assert_raise Error, ~r/invalid_command/, fn ->
      Server.with_owned([executable: "tmux"], fn _server -> send(parent, :called) end)
    end

    refute_received :called
  end
end
