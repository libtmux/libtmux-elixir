alias LibTmux.{Program, Ref, Selection, Server, Snapshot}

for key <- Map.keys(System.get_env()),
    key in ["TMUX", "TMUX_PANE"] or String.starts_with?(key, "LIBTMUX_SOCKET"),
    do: System.delete_env(key)

tmux = System.find_executable("tmux") || raise "tmux is not on PATH"
hash = System.find_executable("sha256sum") || raise "sha256sum is required"

socket =
  Server.with_owned([executable: tmux], fn server ->
    Server.new_session!(server, "compare", command: {:argv, ["/bin/cat"]})
    pane = server |> Server.snapshot!() |> Snapshot.panes() |> Selection.one!()
    {:ok, target} = Ref.from_observation(pane)

    directory = Path.dirname(server.socket)
    left_path = Path.join(directory, "left; input")
    right_path = Path.join(directory, "right")
    input = "one complete file\n"
    File.write!(left_path, input)
    {_, 0} = System.cmd("mkfifo", [right_path])

    # docs:begin workers
    {:ok, _report} = Program.capabilities(server, target)
    {:ok, right} = Program.start(server, target, [hash, "--", right_path])
    {:ok, left} = Program.start(server, target, [hash, "--", left_path])

    {:ok, %{exit: {:status, 0}, screen: screen}} = Program.await(left, 3_000)
    digest = Base.encode16(:crypto.hash(:sha256, input), case: :lower)
    true = String.contains?(screen, digest)
    IO.puts("left exit=0 sha256=#{digest}")

    {:error, %{kind: :program_timeout}} = Program.await(right, 50)

    {:ok, %{exit: {:signal, 15}, cleanup: :retired}} =
      Program.cancel(right, 3_000)

    IO.puts("right signal=15 cleanup=retired")
    {:ok, %{exit: {:status, 0}, screen: ^screen}} = Program.await(left, 3_000)
    # docs:end workers

    server.socket
  end)

false = File.exists?(socket)
