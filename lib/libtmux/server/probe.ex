defmodule LibTmux.Server.Probe do
  @moduledoc false

  alias LibTmux.{Codec, Command, Error, Server}

  @profile ~S"#{version}:#{pid}"
  @profile_bytes 64
  @silent_wait ~r/\Await-for(?: -[LSU])? [A-Za-z0-9_.:@][A-Za-z0-9_.:@-]*\z/

  # The qualified tmux releases have no after-list-commands hook. Use this
  # command for internal reads and receipts that must leave host hooks alone.
  def command(format), do: Command.new("list-commands", ["-F", format, "list-commands"])

  def profile_command, do: command(@profile)

  def read_command(commands, hook, target, options \\ []) do
    target_flags = if target, do: ["-t", target], else: []
    marker = "libtmux-read-" <> Base.encode16(:crypto.strong_rand_bytes(12))
    receipt = command(marker)
    global = Command.new("show-hooks", ["-g", "--", hook])
    local = Command.new("show-hooks", target_flags ++ ["--", hook])
    condition = Keyword.get(options, :condition, ~S"#{session_id}")
    qualified = render_queue([global, receipt, local, receipt | commands])

    otherwise =
      cond do
        is_nil(target) -> [render_queue([receipt, receipt | commands])]
        fallback = options[:fallback] -> [Command.render(fallback)]
        true -> []
      end

    native = Command.new("if-shell", ["-F"] ++ target_flags ++ [condition, qualified | otherwise])
    {native, {marker <> "\n", hook}}
  end

  def read_reply(output, {marker, hook}) do
    with [global, rest] <- :binary.split(output, marker),
         [local, value] <- :binary.split(rest, marker) do
      effective = if local == "", do: global, else: local

      if silent_hook?(effective, hook) do
        {:ok, value}
      else
        {:error,
         %Error{
           kind: :unqualified_hook,
           phase: :parse,
           certainty: :observed,
           details: %{hook: hook}
         }}
      end
    else
      _ -> {:error, %Error{kind: :invalid_reply, phase: :parse, certainty: :observed}}
    end
  end

  defp render_queue(commands), do: Enum.map_join(commands, " ; ", &Command.render/1)

  defp silent_hook?("", _hook), do: true

  # Native wait, signal, lock and unlock do not write to stdout. Parse
  # only their canonical printed form with bare channel names.
  defp silent_hook?(reply, hook) do
    prefix = hook <> "["
    size = byte_size(prefix)

    case reply |> :binary.split("\n", [:global]) |> Enum.reverse() do
      ["", ^hook] ->
        true

      ["" | rows] ->
        Enum.all?(rows, fn row ->
          with [<<^prefix::binary-size(^size), key::binary>>, commands] <-
                 :binary.split(row, "] "),
               true <- Regex.match?(~r/\A[0-9]+\z/, key) do
            commands
            |> :binary.split([" ; ", " ;; "], [:global])
            |> Enum.all?(&Regex.match?(@silent_wait, &1))
          else
            _ -> false
          end
        end)

      _ ->
        false
    end
  end

  def profile(server, deadline) do
    with {:ok, %{stdout: row}} <-
           Server.run(server, profile_command(),
             deadline: deadline,
             max_stdout_bytes: @profile_bytes
           ) do
      decode_profile(row)
    end
  end

  def decode_daemon_identity(row, expected \\ nil) do
    with [pid, started] <- :binary.split(row, " "),
         {:ok, pid} <- Codec.decode_field(pid <> "\n", :integer, min: 1, max: 2_147_483_647),
         {:ok, started} <- Codec.decode_field(started, :integer, min: 1),
         identity = {pid, started},
         :ok <- match_daemon_identity(identity, expected) do
      {:ok, identity}
    else
      {:error, _} = error -> error
      _ -> {:error, %Error{kind: :invalid_reply, phase: :parse, certainty: :acknowledged}}
    end
  end

  defp match_daemon_identity(_identity, nil), do: :ok
  defp match_daemon_identity(identity, identity), do: :ok

  defp match_daemon_identity(_identity, _expected) do
    {:error, %Error{kind: :stale_target, certainty: :observed, path: [:target]}}
  end

  defp decode_profile(row) do
    with [release, pid] when release != "" <- :binary.split(row, ":", [:global]),
         :nomatch <- :binary.match(release, ["\n", "\r"]),
         {:ok, pid} <- Codec.decode_field(pid, :integer, min: 1, max: 2_147_483_647) do
      {:ok, release, pid}
    else
      _ -> {:error, %Error{kind: :identity_unavailable, phase: :parse, certainty: :no_write}}
    end
  end
end
