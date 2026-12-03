defmodule LibTmuxMcp.MessageTest do
  use ExUnit.Case, async: true

  alias LibTmuxMcp.Message

  test "bounds and validates request envelopes" do
    assert {:request, 1, "ping", %{}} =
             Message.decode(~S|{"jsonrpc":"2.0","id":1,"method":"ping"}|)

    assert :invalid = Message.decode(~S|{"jsonrpc":"2.0","id":null,"method":"ping"}|)
    assert :invalid = Message.decode(~S|[{"jsonrpc":"2.0","id":1,"method":"ping"}]|)
    assert :parse_error = Message.decode(~S|{"method":"ping","method":"tools/call"}|)
    assert :parse_error = Message.decode(String.duplicate("[", 40) <> String.duplicate("]", 40))
  end

  test "oversized output becomes a bounded correlated error" do
    encoded = Message.result(1, %{payload: String.duplicate("x", Message.max_frame())})
    assert IO.iodata_length(encoded) < 200

    assert %{"id" => 1, "error" => %{"code" => -32001}} =
             encoded |> IO.iodata_to_binary() |> JSON.decode!()
  end
end
