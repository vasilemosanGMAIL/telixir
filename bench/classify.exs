# Telling an update from an MTProto service message (Telixir.MTProto.Service.classify/1), once per
# received message. Before: Telixir.TL.MTProto.decode/1 ran on every update and raised and rescued
# Telixir.TL.DecodeError for its unknown constructor. After: Telixir.TL.MTProto.known?/1 checks the id.
#
#     mix run bench/classify.exs

# A small update (updatesTooLong) and a 1 KiB updateShortMessage-sized body.
small = <<0xE317AF7E::little-32>>
larger = <<0x313BC7F8::little-32>> <> :crypto.strong_rand_bytes(1020)
pong = %{_: :pong, msg_id: 1, ping_id: 2} |> Telixir.TL.MTProto.encode() |> IO.iodata_to_binary()

# The previous Telixir.MTProto.Service.classify/1, whole: the rpc_result and gzip_packed clauses come
# first in both versions.
old = fn
  <<0xF35C6D01::little-32, req_msg_id::little-64, result::binary>> ->
    {:rpc_result, req_msg_id, result}

  <<0x3072CFA1::little-32, _rest::binary>> = body ->
    {:gzip, body}

  body ->
    case Telixir.TL.MTProto.decode(body) do
      {:ok, object} -> {:service, object}
      {:error, %Telixir.TL.DecodeError{reason: {:unknown_constructor, _id}}} -> {:update, body}
      {:error, error} -> {:invalid, error}
    end
end

Benchee.run(
  %{
    "before: decode, update" => fn -> old.(small) end,
    "after: known?, update" => fn -> Telixir.MTProto.Service.classify(small) end,
    "before: decode, 1 KiB update" => fn -> old.(larger) end,
    "after: known?, 1 KiB update" => fn -> Telixir.MTProto.Service.classify(larger) end,
    "before: decode, pong" => fn -> old.(pong) end,
    "after: known?, pong" => fn -> Telixir.MTProto.Service.classify(pong) end
  },
  time: 5,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
