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
