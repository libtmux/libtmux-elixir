defmodule LibTmux.Program.Owner do
  @moduledoc false
  use GenServer

  alias LibTmux.Deadline

  defstruct [
    :socket,
    :monitors,
    :release_from,
    :deadline,
    :completion,
    result: :provisional,
    cancelled: false
  ]

  def attach(socket, lifetime, daemon, environment, deadline) do
    with {:ok, remaining} <- remaining(deadline),
         {:ok, owner} <-
           GenServer.start(__MODULE__, {socket, lifetime, daemon}, timeout: remaining) do
      case release(owner, socket, environment, deadline) do
        {:ok, child} ->
          {:ok, owner, child}

        {:error, _reason} = error ->
          Process.exit(owner, :kill)
          error
      end
    end
  end

  def wait_for_completion(completion, deadline) do
    monitor = Process.monitor(completion)

    try do
      receive do
        {:DOWN, ^monitor, :process, ^completion, _reason} -> :ok
      after
        Deadline.remaining(deadline) -> :timeout
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp release(owner, socket, environment, deadline) do
    with :ok <- :gen_tcp.controlling_process(socket, owner),
         {:ok, remaining} <- remaining(deadline) do
      GenServer.call(owner, {:release, environment, deadline}, remaining)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :owner_exited}
  end

  @impl true
  def init({socket, lifetime, daemon}) do
    {:ok,
     %__MODULE__{socket: socket, monitors: [Process.monitor(lifetime), Process.monitor(daemon)]}}
  end

  @impl true
  def handle_call({:release, environment, deadline}, from, %{result: :provisional} = state) do
    with {:ok, remaining} <- remaining(deadline),
         :ok <- :inet.setopts(state.socket, active: :once, send_timeout: min(remaining, 50)),
         {:ok, _remaining} <- remaining(deadline),
         :ok <- :gen_tcp.send(state.socket, release_frame(environment)) do
      {:noreply, %{state | result: :releasing, release_from: from, deadline: deadline}}
    else
      {:error, _reason} = error -> {:stop, :normal, error, state}
    end
  end

  def handle_call(:result, _from, state), do: {:reply, state.result, state}

  def handle_call(:join, _from, %{result: :running, completion: completion} = state),
    do: {:reply, {:pending, completion}, state}

  def handle_call(:join, _from, state), do: {:reply, state.result, state}

  def handle_call({:cancel, deadline}, _from, %{result: :running, cancelled: false} = state) do
    with {:ok, remaining} <- remaining(deadline),
         :ok <- :inet.setopts(state.socket, send_timeout: min(remaining, 50)),
         {:ok, _remaining} <- remaining(deadline),
         :ok <- :gen_tcp.send(state.socket, "Q") do
      {:reply, :ok, %{state | cancelled: true}}
    else
      {:error, :closed} -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:cancel, _deadline}, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info({:tcp, socket, frame}, %{socket: socket, result: :releasing} = state) do
    with <<"S ", child::binary>> <- frame,
         {child, "\n"} when child > 0 <- Integer.parse(child),
         {:ok, _remaining} <- remaining(state.deadline),
         :ok <- :inet.setopts(socket, active: :once) do
      completion = completion_signal()
      GenServer.reply(state.release_from, {:ok, child})

      {:noreply,
       %{state | result: :running, completion: completion, release_from: nil, deadline: nil}}
    else
      {:error, reason} -> release_failed(state, reason)
      _ -> release_failed(state, release_error(frame))
    end
  end

  def handle_info({:tcp, socket, frame}, %{socket: socket, result: :running} = state) do
    :gen_tcp.close(socket)
    settle(state, decode(frame))
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state),
    do: channel_lost(state, :closed)

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state),
    do: channel_lost(state, reason)

  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    if monitor in state.monitors, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp channel_lost(%{result: :releasing} = state, reason), do: release_failed(state, reason)

  defp channel_lost(%{result: :running} = state, reason),
    do: settle(state, {:error, {:unknown_cleanup, reason}})

  defp channel_lost(state, _reason), do: {:noreply, state}

  # `G`, the entry count, the block's byte length, then each `NAME=VALUE` and a NUL.
  defp release_frame(environment) do
    block = Enum.map(environment, &[&1, 0])
    ["G", <<length(environment)::8, IO.iodata_length(block)::16>>, block]
  end

  defp completion_signal do
    owner = self()

    spawn(fn ->
      monitor = Process.monitor(owner)

      receive do
        {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
      end
    end)
  end

  defp settle(state, result) do
    # The signal wakes callers. This owner retains the native evidence.
    Process.exit(state.completion, :shutdown)
    {:noreply, %{state | result: result, completion: nil}}
  end

  defp release_error(frame) do
    case decode(frame) do
      {:ok, {:launch_failed, errno}} -> {:launch_failed, errno}
      _ -> :invalid_fork_receipt
    end
  end

  defp release_failed(state, reason) do
    GenServer.reply(state.release_from, {:error, reason})
    {:stop, :normal, state}
  end

  defp remaining(deadline) do
    case Deadline.remaining(deadline) do
      0 -> {:error, :timeout}
      remaining -> {:ok, remaining}
    end
  end

  defp decode(<<"E ", number::binary>>), do: number(number, :status, 0..255)
  defp decode(<<"K ", number::binary>>), do: number(number, :signal, 1..64)
  defp decode(<<"X ", number::binary>>), do: number(number, :launch_failed, 1..4095)
  defp decode("J\n"), do: {:error, {:exit_unproved, :retired}}
  defp decode(_), do: {:error, :unknown_cleanup}

  defp number(number, type, range) do
    with {value, "\n"} <- Integer.parse(number),
         true <- value in range do
      {:ok, {type, value}}
    else
      _ -> {:error, :unknown_cleanup}
    end
  end
end
