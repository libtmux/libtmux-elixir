defmodule LibTmux.ExampleCheck do
  @moduledoc false
  # Runs the shipped examples from the packed package. Each example starts and
  # stops its own tmux server through the library; this check puts the tmux
  # under test first on PATH, gives the program a TMPDIR of its own, and proves
  # afterwards that no directory, socket or process of that server is left.

  alias LibTmux.Transport.OneShot

  @cleared_selectors ["TMUX", "TMUX_PANE", "LIBTMUX_SOCKET", "LIBTMUX_SOCKET_PATH"]
  @cleared_erl ["ERL_LIBS", "ELIXIR_ERL_OPTIONS", "ERL_AFLAGS", "ERL_ZFLAGS"]
  @vm_started "libtmux packed example VM started\n"

  def executable(env \\ System.get_env(), find_executable \\ &System.find_executable/1) do
    non_blank(env["LIBTMUX_TEST_TMUX"]) ||
      non_blank(env["LIBTMUX_TMUX"]) ||
      find_executable.("tmux") ||
      raise "packed examples require tmux"
  end

  def run(package, consumer, mix, elixir) do
    ebin = Path.join(package, "_build/prod/lib/libtmux/ebin")
    executable = executable()

    code = ~S"""
    [expected, example | arguments] = System.argv()
    System.argv(arguments)
    {:ok, _} = Application.ensure_all_started(:libtmux)
    Code.require_file(example)
    for module <- Application.spec(:libtmux, :modules) do
      path = module |> :code.which() |> List.to_string() |> Path.dirname() |> Path.expand()
      true = path == Path.expand(expected)
    end
    """

    context = %{
      package: package,
      consumer: consumer,
      ebin: ebin,
      mix: mix,
      elixir: elixir,
      executable: executable,
      code: code
    }

    timeout = packed_vm_timeout!()
    parallel = max(System.schedulers_online(), 4)

    check_quickstart(context)

    for name <- ["query_values", "encoding_values"] do
      Task.async(fn ->
        check_pure_example(context, name, timeout)
        IO.puts("PASS: packed #{name}; executed public reference examples")
      end)
    end
    |> Task.await_many(timeout)

    [readme_result] = example(context, Path.join(package, "examples/readme.exs"))
    check("readme", readme_result)
    IO.puts("PASS: packed readme; owned server and pane processes exited")

    tmux_tasks =
      for name <- [
            "private_server",
            "choose_server",
            "filtering",
            "snapshot_changes",
            "capture_and_filter",
            "capture_diagnostics",
            "navigate",
            "watch_window",
            "send_keys",
            "rename_window",
            "create_window",
            "move_window",
            "set_layout",
            "one_shot_actions",
            "window_membership",
            "managed_control",
            "capabilities",
            "capture_and_read"
          ] do
        fn ->
          [result] = example(context, Path.join(package, "examples/#{name}.exs"))
          check(name, result)
          IO.puts("PASS: packed #{name}; owned server and pane processes exited")
        end
      end

    tail_tasks = [
      fn ->
        [normal, faults] =
          cases(context, "recovery_cases.exs", Path.join(package, "examples/recover_command.exs"))

        check("recover_command", normal)

        %{
          "recovery_cases" => "ok",
          "inspected_before_scope_exit" => true,
          "native_exited" => true
        } =
          faults

        IO.puts(
          "PASS: packed recovery example; admission, uncertainty, context loss and primary cleanup evidence"
        )
      end,
      fn ->
        [normal, faults] =
          cases(
            context,
            "supervision_cases.exs",
            Path.join(package, "examples/supervised_control.exs")
          )

        check("supervised_control", normal)

        %{"supervision_cases" => "ok", "native_exited" => true, "unknown_cleanup_refused" => true} =
          faults

        IO.puts(
          "PASS: packed supervision recipe; stale handles, explicit recovery and unknown cleanup"
        )
      end,
      fn -> check_program(context) end,
      fn -> singleton_argv(context) end,
      fn -> failure_paths(context) end,
      fn -> check_mix_recipes(context) end,
      fn -> check_escript(context) end,
      fn -> check_embedded_escript(context) end,
      fn -> check_cli_delivery(context) end
    ]

    (tmux_tasks ++ tail_tasks)
    |> Task.async_stream(fn task -> task.() end,
      max_concurrency: parallel,
      ordered: true,
      timeout: 180_000
    )
    |> Enum.each(fn {:ok, _} -> :ok end)
  end

  defp check_quickstart(%{mix: mix, package: package, executable: executable}) do
    {output, status} =
      System.cmd(
        mix,
        [
          "test",
          "test/quickstart_example_integration_test.exs",
          "--include",
          "integration",
          "--warnings-as-errors",
          "--seed",
          "624498"
        ],
        env: [
          {"MIX_ENV", "test"},
          {"LIBTMUX_QUICKSTART_PACKAGE", package},
          {"LIBTMUX_TEST_TMUX", executable}
        ],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("packed quickstart failed with exit #{status}\n#{output}")
    IO.puts("PASS: packed standalone quickstart; success, failure and process retirement")
  end

  defp packed_vm_timeout! do
    case Integer.parse(System.get_env("LIBTMUX_PACKED_VM_TIMEOUT_MS", "60000")) do
      {timeout, ""} when timeout in 1..600_000 -> timeout
      _ -> raise "LIBTMUX_PACKED_VM_TIMEOUT_MS must be an integer in 1..600000"
    end
  end

  defp check_pure_example(context, name, timeout) do
    example = Path.join(context.package, "examples/#{name}.exs")
    code = "IO.write(#{inspect(@vm_started)})\n" <> context.code
    argv = ["-pa", context.ebin, "-e", code, "--", context.ebin, example]
    started = System.monotonic_time(:millisecond)

    result =
      OneShot.run(context.elixir, argv,
        cwd: context.consumer,
        env: pure_env(),
        timeout: timeout,
        max_total_bytes: 16_384
      )

    case result do
      {:ok, %{stdout: @vm_started <> stdout, stderr: "", exit_status: 0, cleanup: :retired}} ->
        if JSON.decode(stdout) != {:ok, %{name => "ok"}} do
          fail_pure_example(
            example,
            timeout,
            started,
            "example execution",
            {:invalid_json, stdout}
          )
        end

      {:ok, %{stdout: stdout} = output} ->
        fail_pure_example(example, timeout, started, pure_stage(stdout), output)

      {:error, error} ->
        stage = pure_stage(Map.get(error.details, :stdout, ""))
        fail_pure_example(example, timeout, started, stage, error)
    end
  end

  defp pure_stage(@vm_started <> _stdout), do: "example execution"
  defp pure_stage(_stdout), do: "VM startup"

  defp fail_pure_example(example, timeout, started, stage, result) do
    elapsed = System.monotonic_time(:millisecond) - started

    raise "packed example #{example} during #{stage} " <>
            "(elapsed #{elapsed} ms, deadline #{timeout} ms)\n" <>
            inspect(result, limit: :infinity, printable_limit: 16_384)
  end

  defp check_escript(context) do
    sandbox = sandbox(context)
    delivery = Path.join(sandbox.root, "delivery")

    try do
      File.mkdir!(delivery)
      app = build_escript(context, sandbox, EscriptPane, "escript_pane")

      # Mix can print diagnostics while preparing the helper beside the escript.
      File.mkdir!(Path.join(app, "config"))

      File.write!(Path.join(app, "config/config.exs"), """
      IO.puts("Loading the escript consumer")
      """)

      escript = Path.join(delivery, "escript_pane")
      helper = Path.join(delivery, "libtmux_io")
      staged_helper = Path.join(sandbox.root, "compiled-helper")
      expression = "File.cp!(LibTmux.Transport.Native.executable(), hd(System.argv()))"

      mix_in_escript_project!(app, sandbox, [
        "run",
        "--no-start",
        "-e",
        expression,
        "--",
        staged_helper
      ])

      File.rename!(Path.join(app, "escript_pane"), escript)
      File.rename!(app, Path.join(sandbox.root, "moved-project"))
      options = [cd: sandbox.tmp, env: sandbox.env, stderr_to_stdout: true]

      {output, 1} = System.cmd(escript, [], options)
      true = String.contains?(output, "cannot read native helper file: no such file or directory")
      check_cleanup(sandbox.tmp)

      File.rename!(staged_helper, helper)
      File.chmod!(helper, 0o644)
      {output, 1} = System.cmd(escript, [], options)
      true = String.contains?(output, "native helper must be a regular executable file")
      check_cleanup(sandbox.tmp)

      File.chmod!(helper, 0o755)
      {"%0\n", 0} = System.cmd(escript, [], options)
      check_cleanup(sandbox.tmp)
    after
      File.rm_rf!(sandbox.root)
    end

    IO.puts("PASS: packed escript starts a pane with its relocated sidecar")
  end

  defp check_embedded_escript(context) do
    sandbox = sandbox(context)
    delivery = Path.join(sandbox.root, "delivery")
    cwd = Path.join(sandbox.root, "cwd")

    try do
      File.mkdir!(delivery)
      File.mkdir!(cwd)
      app = build_escript(context, sandbox, EmbeddedEscriptPane, "embedded_escript_pane")

      escript = Path.join(delivery, "copied-pane")
      File.cp!(Path.join(app, "escript_pane"), escript)
      File.rename!(app, Path.join(sandbox.root, "moved-project"))
      File.chmod!(escript, 0o555)
      File.chmod!(delivery, 0o555)
      File.chmod!(cwd, 0o555)

      options = [cd: cwd, env: sandbox.env, stderr_to_stdout: true]
      tasks = for _ <- 1..2, do: Task.async(fn -> System.cmd(escript, [], options) end)
      [{"%0\n", 0}, {"%0\n", 0}] = Task.await_many(tasks, 30_000)
      check_cleanup(sandbox.tmp)

      tmux = Path.join([sandbox.root, "bin", "tmux"])
      File.rm!(tmux)
      File.ln_s!("/bin/false", tmux)
      {output, 1} = System.cmd(escript, [], options)
      true = String.contains?(output, "LibTmux.Error")
      check_cleanup(sandbox.tmp)
      ["copied-pane"] = File.ls!(delivery)
      [] = File.ls!(cwd)
    after
      for directory <- [delivery, cwd], File.dir?(directory), do: File.chmod!(directory, 0o700)
      File.rm_rf!(sandbox.root)
    end

    IO.puts("PASS: copied single-file escript; parallel runs and error cleanup")
  end

  defp build_escript(context, sandbox, module, source) do
    app = Path.join(sandbox.root, "project")
    File.mkdir_p!(Path.join(app, "lib"))

    File.write!(Path.join(app, "mix.exs"), """
    defmodule EscriptPane.MixProject do
      use Mix.Project
      def project do
        [
          app: :escript_pane,
          version: "0.1.0",
          deps: [{:libtmux, path: #{inspect(context.package)}}],
          escript: [main_module: #{inspect(module)}]
        ]
      end
    end
    """)

    File.cp!(
      Path.join(context.package, "examples/#{source}.exs"),
      Path.join(app, "lib/#{source}.ex")
    )

    mix_in_escript_project!(app, sandbox, ["escript.build"])
    app
  end

  defp mix_in_escript_project!(app, sandbox, arguments) do
    env = List.keystore(sandbox.env, "MIX_ENV", 0, {"MIX_ENV", "prod"})
    options = [cd: app, env: env, stderr_to_stdout: true]
    mix = System.find_executable("mix") || raise "Mix is required"
    {output, status} = System.cmd(mix, arguments, options)
    if status != 0, do: raise("mix #{hd(arguments)} exited #{status}\n#{output}")
    :ok
  end

  # The packed library runs in a VM of its own, as a consumer would run it.
  def pure_env(env \\ System.get_env()) do
    Map.drop(env, cleared_keys(env))
  end

  def sandbox_env(root, env \\ System.get_env()) do
    kept =
      env
      |> pure_env()
      |> Map.put("PATH", Path.join(root, "bin") <> ":" <> Map.get(env, "PATH", ""))
      |> Map.put("TMPDIR", Path.join(root, "tmp"))
      |> Enum.to_list()

    cleared = Enum.map(cleared_keys(env), &{&1, nil})
    kept ++ cleared
  end

  defp cleared_keys(env) do
    socket_vars =
      env
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "LIBTMUX_SOCKET"))

    Enum.uniq(@cleared_selectors ++ @cleared_erl ++ socket_vars)
  end

  defp non_blank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp non_blank(_value), do: nil

  # A fresh TMPDIR and a `tmux` first on PATH, so the program starts the tmux
  # under test and every directory it makes lands where this check can see it.
  defp sandbox(context) do
    root =
      Path.join(
        System.tmp_dir!(),
        "ltx-example-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "bin"))
    File.mkdir!(Path.join(root, "tmp"))
    File.chmod!(root, 0o700)
    File.ln_s!(context.executable, Path.join([root, "bin", "tmux"]))

    %{root: root, tmp: Path.join(root, "tmp"), env: sandbox_env(root)}
  end

  # Runs one program as a plain child process and returns its JSON lines. A
  # plain child, not OneShot: OneShot retires every descendant on exit and would
  # hide a server the program forgot to stop.
  defp program(context, arguments, expected_status \\ 0) do
    sandbox = sandbox(context)

    try do
      {output, status} =
        System.cmd(context.elixir, arguments,
          cd: context.consumer,
          env: sandbox.env,
          stderr_to_stdout: true
        )

      if status != expected_status,
        do: raise("exit #{status}, expected #{expected_status}: #{output}")

      check_cleanup(sandbox.tmp)
      {output, sandbox}
    after
      File.rm_rf!(sandbox.root)
    end
  end

  defp json_lines(output),
    do: output |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

  defp example(context, example), do: context |> example_output(example) |> json_lines()

  defp example_output(context, example) do
    {output, _sandbox} =
      program(context, ["-pa", context.ebin, "-e", context.code, "--", context.ebin, example])

    output
  end

  defp check_program(context) do
    comparator = Path.join(context.package, "examples/compare_program_files.exs")
    run_to_exit = Path.join(context.package, "examples/run_application.exs")
    interactive = Path.join(context.package, "examples/interact_with_application.exs")
    true = Enum.all?([comparator, run_to_exit, interactive], &File.regular?/1)
    {version, 0} = System.cmd(context.executable, ["-V"])

    if from_3_8?(version) do
      digest =
        :sha256
        |> :crypto.hash("one complete file\n")
        |> Base.encode16(case: :lower)

      expected = "left exit=0 sha256=#{digest}\nright signal=15 cleanup=retired\n"
      ^expected = example_output(context, comparator)
      IO.puts("PASS: packed owned program comparator; observed exit, signal and teardown")

      "exit=0 pane=removed\n" = example_output(context, run_to_exit)
      IO.puts("PASS: packed owning application run; observed exit and pane removal")

      "exit=0 input_bytes=5 pane=removed\n" = example_output(context, interactive)
      IO.puts("PASS: packed interactive application; observed PTY input and pane removal")
    else
      IO.puts(
        "SKIP: packed owned program examples require tmux 3.8 or newer; sources are present"
      )
    end
  end

  # Owned programs and `wait-for -E` both start at tmux 3.8.
  defp from_3_8?(version) do
    [major, minor] = Regex.run(~r/(\d+)\.(\d+)/, version, capture: :all_but_first)
    {String.to_integer(major), String.to_integer(minor)} >= {3, 8}
  end

  defp cases(context, script, example) do
    {output, _sandbox} =
      program(context, [
        "-pa",
        context.ebin,
        Path.expand("../../test/support/#{script}", __DIR__),
        example
      ])

    json_lines(output)
  end

  defp singleton_argv(context) do
    {output, _sandbox} =
      program(context, [
        "-pa",
        context.ebin,
        Path.expand("../../test/support/split_argv_lifetime.exs", __DIR__),
        context.elixir,
        context.ebin,
        context.package
      ])

    [result] = json_lines(output)

    %{
      "singleton_argv" => "ok",
      "creating_beam_exited" => true,
      "respawn" => "ok",
      "removed_copy_respawn_exit" => 1,
      "tmux" => version,
      "borrowed_control" => %{"status" => status, "evidence" => evidence}
    } = result

    IO.puts("PASS: packed one-shot singleton argv survives caller exit and respawns")

    case status do
      "passed" ->
        IO.puts("PASS: packed borrowed-control singleton argv on tmux #{version} (#{evidence})")

      "skipped" ->
        IO.puts("SKIP: packed borrowed-control singleton argv on tmux #{version} (#{evidence})")
    end
  end

  # A failing caller still reaches teardown; a halted VM leaves its server to
  # the native helper, which retires it.
  defp failure_paths(context) do
    start = ~S"""
    {:ok, _} = Application.ensure_all_started(:libtmux)
    alias LibTmux.Server
    tmux = System.find_executable("tmux")
    """

    raising =
      start <>
        ~S"""
        Server.with_owned([executable: tmux], fn server ->
          {:ok, _} = Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})
          raise "caller failed"
        end)
        """

    {output, _sandbox} = program(context, ["-pa", context.ebin, "-e", raising], 1)
    true = String.contains?(output, "caller failed")
    IO.puts("PASS: owned example server retires after caller failure")

    halting =
      start <>
        ~S"""
        Server.with_owned([executable: tmux], fn server ->
          {:ok, _} = Server.new_session(server, "demo", command: {:argv, ["/bin/cat"]})
          System.halt(7)
        end)
        """

    sandbox = sandbox(context)

    try do
      {_output, 7} =
        System.cmd(context.elixir, ["-pa", context.ebin, "-e", halting],
          cd: context.consumer,
          env: sandbox.env,
          stderr_to_stdout: true
        )

      # The directory stays because the VM never ran its stop step; the server does not.
      [] = listeners(sandbox.tmp)
      [] = holders(sandbox.tmp)
    after
      File.rm_rf!(sandbox.root)
    end

    IO.puts("PASS: a halted caller leaves no server behind")
  end

  defp check_mix_recipes(%{package: package, consumer: consumer, mix: mix} = context) do
    File.write!(Path.join(consumer, "mix.exs"), """
    defmodule ExampleConsumer.MixProject do
      use Mix.Project
      def project, do: [app: :example_consumer, version: "0.1.0",
        deps: [{:libtmux, path: #{inspect(package)}}]]
      def application, do: []
    end
    """)

    {_output, 0} =
      System.cmd(mix, ["compile", "--warnings-as-errors"],
        cd: consumer,
        env: [{"MIX_ENV", "prod"}],
        stderr_to_stdout: true
      )

    File.cp!(
      Path.join(package, "examples/capture_and_filter.exs"),
      Path.join(consumer, "capture_and_filter.exs")
    )

    File.cp_r!(Path.join(package, "examples"), Path.join(consumer, "examples"))

    for {name, script} <- [
          {"readme", "examples/readme.exs"},
          {"capture_and_filter", "capture_and_filter.exs"},
          {"snapshot_changes", "examples/snapshot_changes.exs"},
          {"managed_control", "examples/managed_control.exs"},
          {"recover_command", "examples/recover_command.exs"}
        ] do
      {output, 0} = run_mix_example(context, mix, [script])

      # Mix prints compile progress before the program's own line.
      [result] =
        output
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "{"))
        |> Enum.map(&JSON.decode!/1)

      check(name, result)
    end

    check_interactive_readme(context, mix)
    IO.puts("PASS: documented Mix commands in a separate installed consumer")
  end

  defp check_interactive_readme(context, mix) do
    script = "examples/interactive.exs"

    diagnostic = """
    Timed out after 650 ms waiting for SAVED 1. Last screen:
    READY
    Type a note and press Enter.
    """

    {"SAVED 1\n", 0} = run_mix_example(context, mix, [script])
    {^diagnostic, 124} = run_mix_example(context, mix, [script, "--omit-enter"])
    IO.puts("PASS: packed README terminal test; receipt, missing Enter and cleanup")
  end

  defp run_mix_example(context, mix, arguments) do
    sandbox = sandbox(context)

    try do
      result =
        System.cmd(mix, ["run" | arguments],
          cd: context.consumer,
          env: [{"MIX_ENV", "prod"} | sandbox.env],
          stderr_to_stdout: true
        )

      check_cleanup(sandbox.tmp)
      result
    after
      File.rm_rf!(sandbox.root)
    end
  end

  # Nothing of the example's server may remain: no directory, no listening
  # socket and no process that names the directory on its command line.
  defp check_cleanup(tmp) do
    [] = Path.wildcard(Path.join(tmp, "libtmux-*"))
    [] = listeners(tmp)
    [] = holders(tmp)
    :ok
  end

  defp listeners(prefix) do
    "/proc/net/unix"
    |> File.read!()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case String.split(line) do
        [_, _, _, _, _, _, _inode, path] ->
          if String.contains?(path, prefix), do: [path], else: []

        _other ->
          []
      end
    end)
  end

  defp holders(prefix) do
    for cmdline <- Path.wildcard("/proc/[0-9]*/cmdline"),
        {:ok, text} <- [File.read(cmdline)],
        String.contains?(text, prefix),
        do: cmdline |> Path.split() |> Enum.at(2)
  end

  defp check("snapshot_changes", %{
         "removed" => [["$1", 7, "@0"]],
         "added" => [],
         "destination_indexes" => [8],
         "held_destination_indexes" => [7, 8],
         "window" => "@0",
         "panes" => ["%0", "%2"],
         "same_panes" => true
       }),
       do: :ok

  defp check("capture_and_filter", %{"active_panes" => ["%0"]}), do: :ok

  defp check("window_membership", %{"shared_indexes" => [8]}), do: :ok

  defp check("capture_diagnostics", %{
         "narrow" => %{
           "commands" => 15,
           "fallbacks" => [
             %{
               "entity" => "pane",
               "bulk_command" => cutoff,
               "batch_commands" => 2,
               "individual_commands" => 0
             }
           ]
         },
         "wide" => %{"commands" => 13, "fallbacks" => []},
         "stopped" => %{
           "commands" => cutoff,
           "fallbacks" => [
             %{"entity" => "pane", "batch_commands" => 0, "individual_commands" => 0}
           ]
         }
       }),
       do: :ok

  defp check("navigate", %{"session" => "work", "window" => "@0", "pane" => "%0"}), do: :ok

  defp check("watch_window", %{"window" => "@0", "name" => "ready"}), do: :ok

  defp check("send_keys", %{"received" => "first note"}), do: :ok

  defp check("rename_window", %{"window" => "@0", "name" => "editor"}), do: :ok

  defp check("create_window", %{"window" => "@1", "name" => "logs"}), do: :ok

  defp check("move_window", %{"window" => "@0", "from" => 0, "to" => 7}), do: :ok

  defp check("set_layout", %{"layout" => "even-horizontal", "panes" => ["%0", "%1"]}), do: :ok

  defp check("private_server", %{
         "session" => "$0",
         "created_window" => "@1",
         "windows_before_kill" => 2,
         "remaining_windows" => ["@0"]
       }),
       do: :ok

  defp check("choose_server", %{
         "by_path" => "/run/user/1000/work.sock",
         "by_name" => "work",
         "from_variable" => "work",
         "from_path_variable" => "/tmp/w.sock",
         "default" => "tmux chooses"
       }),
       do: :ok

  defp check("filtering", %{"filtering" => "ok"}), do: :ok

  defp check("readme", %{
         "active_panes" => ["%0"],
         "window" => "editor",
         "created_pane" => "%1",
         "connection_retired" => true
       }),
       do: :ok

  defp check("one_shot_actions", %{
         "created_pane" => "%1",
         "captured_bytes" => bytes,
         "receipt" => "SAVED 1"
       })
       when bytes in 0..4096, do: :ok

  defp check("managed_control", %{
         "created_pane" => "%1",
         "repeated_reads" => 128,
         "connection_retired" => true
       }),
       do: :ok

  defp check("capabilities", %{
         "daemon" => version,
         "event_wait" => decision,
         "same_instance" => true
       }) do
    expected = if from_3_8?(version), do: "available", else: "refused"
    true = decision == expected
    :ok
  end

  defp check("supervised_control", %{
         "supervised_control" => "completed",
         "explicit_reconnect" => true
       }),
       do: :ok

  defp check("recover_command", %{
         "recovery_example" => "completed",
         "connection_retired" => true
       }),
       do: :ok

  defp check("capture_and_read", %{
         "session" => "$0",
         "window" => "@0",
         "pane" => "%0",
         "oneShot" => "%0",
         "control" => "%0",
         "connectionRetired" => true
       }),
       do: :ok

  defp check(name, result),
    do: raise("packed #{name} returned an unexpected result\n#{inspect(result, limit: 20)}")

  defp check_cli_delivery(context) do
    mix = System.find_executable("mix") || raise "Mix is required"
    sandbox = sandbox(context)
    project = Path.join(sandbox.root, "source")
    delivery = Path.join(sandbox.root, "delivery")
    env = List.keystore(sandbox.env, "MIX_ENV", 0, {"MIX_ENV", "prod"})
    options = [cd: project, env: env, stderr_to_stdout: true]
    expression = "PaneDemo.main([])"

    try do
      File.mkdir_p!(Path.join(project, "lib"))
      File.mkdir!(delivery)

      File.write!(Path.join(project, "mix.exs"), """
      defmodule PaneDemo.MixProject do
        use Mix.Project

        def project do
          [
            app: :pane_demo,
            version: "0.1.0",
            deps: [{:libtmux, path: #{inspect(context.package)}}],
            escript: [main_module: EscriptProbe, include_priv_for: [:libtmux]]
          ]
        end
      end
      """)

      File.cp!(
        Path.join(context.package, "examples/pane_demo.exs"),
        Path.join(project, "lib/pane_demo.ex")
      )

      # The exception message is shared by several launch errors. Print the
      # structured failure so the escript check can distinguish helper open
      # from a failure earlier in daemon startup.
      File.write!(Path.join(project, "lib/escript_probe.ex"), """
      defmodule EscriptProbe do
        def main(arguments) do
          PaneDemo.main(arguments)
        rescue
          error in LibTmux.Error ->
            failure = {error.kind, error.phase, error.details[:reason]}
            IO.puts(:stderr, inspect(failure))
            reraise error, __STACKTRACE__
        end
      end
      """)

      {output, 0} = System.cmd(mix, ["run", "-e", expression], options)
      true = String.ends_with?(output, "%0\n")
      check_cleanup(sandbox.tmp)

      {_, 0} = System.cmd(mix, ["release"], options)
      {_, 0} = System.cmd(mix, ["escript.build"], options)

      File.rename!(
        Path.join(project, "_build/prod/rel/pane_demo"),
        Path.join(delivery, "release")
      )

      File.rename!(Path.join(project, "pane_demo"), Path.join(delivery, "pane_demo"))
      File.rename!(project, Path.join(sandbox.root, "moved-source"))

      [helper] =
        Path.wildcard(Path.join(delivery, "release/lib/libtmux-*/ebin/libtmux_io"))

      {:ok, %{type: :regular}} = File.lstat(helper)
      options = Keyword.replace!(options, :cd, delivery)

      release = Path.join(delivery, "release/bin/pane_demo")
      {output, status} = System.cmd(release, ["eval", expression], options)

      unless {output, status} == {"%0\n", 0} do
        raise "packed CLI release expected pane %0, exited #{status}\n#{output}"
      end

      check_cleanup(sandbox.tmp)

      [metadata] = Path.wildcard(Path.join(delivery, "release/releases/*/pane_demo.rel"))
      {:ok, [{:release, _, _, applications}]} = :file.consult(String.to_charlist(metadata))
      true = List.keymember?(applications, :crypto, 0)

      escript = Path.join(delivery, "pane_demo")
      {:ok, parts} = :escript.extract(String.to_charlist(escript), [])
      {:ok, entries} = :zip.list_dir(Keyword.fetch!(parts, :archive))

      [] =
        for {:zip_file, name, _, _, _, _} <- entries,
            List.ends_with?(name, ~c"/libtmux_io"),
            do: name

      {"pure: ok\n", 0} = System.cmd(escript, ["--pure"], options)
      {output, 1} = System.cmd(escript, [], options)
      true = String.starts_with?(output, "{:launch_failed, :spawn, :open_failed}\n")
      check_cleanup(sandbox.tmp)
    after
      File.rm_rf!(sandbox.root)
    end

    IO.puts("PASS: packed CLI from Mix and relocated release; escript boundary reproduced")
  end
end
