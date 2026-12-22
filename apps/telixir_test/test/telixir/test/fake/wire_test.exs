defmodule Telixir.Test.Fake.WireTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Service
  alias Telixir.Test.Fake.Wire

  defp message(body) do
    %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 5, body: body}
  end

  test "messages/1 unpacks a container, each item in its own copy of the message" do
    items = [%{msg_id: 10, seq_no: 1, body: "abcd"}, %{msg_id: 12, seq_no: 3, body: "efgh"}]
    packed = Service.container(items)
    body = IO.iodata_to_binary(packed)
    container = message(body)

    assert [first, second] = Wire.messages(container)
    assert first == %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 10, seq_no: 1, body: "abcd"}
    assert %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 12, seq_no: 3} = second
    assert second.body == "efgh"
  end

  test "messages/1 keeps a single message as it is" do
    single = message(<<0x12345678::little-32, "rest">>)
    assert Wire.messages(single) == [single]
  end

  test "messages/1 keeps a malformed container as one message" do
    # A container that announces two messages but carries one.
    items = [%{msg_id: 10, seq_no: 1, body: "abcd"}]
    [_header | rest] = Service.container(items)
    header = <<0x73F1F8DC::little-32, 2::little-32>>
    body = IO.iodata_to_binary([header | rest])
    malformed = message(body)

    assert Wire.messages(malformed) == [malformed]
  end
end
