defmodule LibTmuxMcp.PaneStream do
  @moduledoc false

  alias LibTmuxMcp.Message

  def new(server, binding, ref, screen) do
    %{
      kind: :stream,
      server_id: server,
      binding: binding,
      ref: ref,
      sequence: 1,
      screen: screen,
      failure: nil
    }
  end

  def record(%{screen: screen} = stream, {:ok, screen}), do: stream

  def record(stream, {:ok, screen}),
    do: %{stream | sequence: stream.sequence + 1, screen: screen}

  def record(stream, {:error, %{error: cause, certainty: certainty}}),
    do: lost(stream, cause, certainty)

  def record(stream, {:error, cause}), do: lost(stream, cause, :unknown)

  def reply(%{failure: failure}, _token, _after_sequence) when not is_nil(failure),
    do: {:error, failure}

  def reply(%{sequence: sequence} = stream, token, after_sequence) do
    sample = if after_sequence < sequence, do: Message.screen(stream.screen)
    gap = if after_sequence + 1 < sequence, do: %{first: after_sequence + 1, last: sequence - 1}
    {:ok, %{stream_id: token, sequence: sequence, sample: sample, gap: gap}}
  end

  defp lost(stream, cause, certainty) do
    %{
      stream
      | screen: nil,
        failure: %{
          error: :stream_lost,
          cause: cause,
          certainty: certainty,
          sequence: stream.sequence
        }
    }
  end
end
