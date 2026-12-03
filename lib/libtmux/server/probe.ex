defmodule LibTmux.Server.Probe do
  @moduledoc false

  alias LibTmux.{Codec, Command, Error, Server}

  @profile ~S"#{version}:#{pid}"
  @profile_bytes 64

  # The qualified tmux releases have no after-list-commands hook. Use this
  # command for internal reads and receipts that must leave host hooks alone.
  def command(format), do: Command.new("list-commands", ["-F", format, "list-commands"])

  def profile_command, do: command(@profile)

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
