defmodule LibTmux.Test.ControlRecords do
  @moduledoc false
  alias LibTmux.Control.Records
  alias LibTmux.Deadline

  def await_retired(records, lease, milliseconds \\ 200) do
    await(records, lease, Deadline.new(milliseconds))
  end

  defp await(records, lease, deadline) do
    case Records.fetch(records, lease) do
      {:ok, %{life: %{wire: :retired}}} = retired ->
        retired

      {:error, _error} = error ->
        error

      pending ->
        if Deadline.remaining(deadline) == 0 do
          {:error, {:wire_not_retired, pending}}
        else
          Process.sleep(1)
          await(records, lease, deadline)
        end
    end
  end
end
