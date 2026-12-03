defmodule LibTmuxMcp.Stdio do
  @moduledoc false

  alias LibTmuxMcp.Message

  @chunk 4096

  def reader(owner) do
    spawn_monitor(fn ->
      monitor = Process.monitor(owner)
      executable = Path.join([:code.lib_dir(:libtmux_mcp), "ebin", "libtmux_mcp_reader"])

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          {:packet, 2},
          {:args, ["/proc/#{System.pid()}/fd/0"]}
        ])

      read_frames(owner, monitor, port, "")
    end)
  end

  def writer(owner) do
    spawn_monitor(fn -> write_frames(owner, Process.monitor(owner)) end)
  end

  defp read_frames(owner, monitor, port, available) do
    case :binary.match(available, "\n") do
      {length, 1} ->
        <<frame::binary-size(^length), "\n", rest::binary>> = available

        if length <= Message.max_frame() do
          send(owner, {:frame, self(), frame})

          receive do
            {:next_frame, ^owner} -> read_frames(owner, monitor, port, rest)
            {:DOWN, ^monitor, :process, ^owner, _} -> :ok
          end
        else
          exit(:frame_limit)
        end

      :nomatch ->
        if byte_size(available) > Message.max_frame(), do: exit(:frame_limit)

        true = Port.command(port, "R", [:nosuspend])

        receive do
          {^port, {:data, bytes}} when byte_size(bytes) in 1..@chunk ->
            read_frames(owner, monitor, port, available <> bytes)

          {^port, {:data, _}} ->
            exit(:invalid_reader_frame)

          {^port, {:exit_status, 0}} when available == "" ->
            :ok

          {^port, {:exit_status, 0}} ->
            exit(:unterminated_frame)

          {^port, {:exit_status, status}} ->
            exit({:read_failed, status})

          {:DOWN, ^monitor, :process, ^owner, _} ->
            :ok
        end
    end
  end

  defp write_frames(owner, monitor) do
    receive do
      {:write, frame} ->
        :ok = IO.write(:stdio, frame)
        send(owner, {:written, self()})
        write_frames(owner, monitor)

      {:DOWN, ^monitor, :process, ^owner, _} ->
        :ok
    end
  end
end
