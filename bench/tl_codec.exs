# TL encode/decode baseline.
#
#     mix run bench/tl_codec.exs
#
# Inputs: the Telethon vectors in apps/telixir_tl/test/fixtures (1,987 objects covering most
# constructors), a typical sendMessage request, and a 10k Vector<long> result.

vectors =
  "apps/telixir_tl/test/fixtures/telethon_vectors.txt"
  |> File.stream!()
  |> Stream.reject(&String.starts_with?(&1, "#"))
  |> Enum.map(fn line ->
    [schema, _name, hex] = String.split(line)
    module = if schema == "mtproto", do: Telixir.TL.MTProto, else: Telixir.TL.Api
    {module, Base.decode16!(hex, case: :lower)}
  end)

objects = Enum.map(vectors, fn {module, bytes} -> {module, module.decode!(bytes)} end)
total_bytes = vectors |> Enum.map(fn {_module, bytes} -> byte_size(bytes) end) |> Enum.sum()
IO.puts("#{length(vectors)} vectors, #{total_bytes} bytes")

send_message = %{
  _: :"messages.sendMessage",
  peer: %{_: :inputPeerUser, user_id: 123_456_789, access_hash: -987_654_321},
  message: "New listing: 2-room apartment, 54 m², city centre. Viewing on Friday at 18:00.",
  random_id: 4_242_424_242,
  no_webpage: true,
  entities: [
    %{_: :messageEntityBold, offset: 0, length: 12},
    %{_: :messageEntityItalic, offset: 14, length: 20}
  ]
}

send_message_bytes = send_message |> Telixir.TL.Api.encode() |> IO.iodata_to_binary()
ids_request = %{_: :"contacts.getContactIDs", hash: 0}
ids = 1..10_000 |> Enum.to_list() |> Telixir.TL.Binary.encode_vector(:int) |> IO.iodata_to_binary()

Benchee.run(
  %{
    "decode all vectors" => fn -> Enum.each(vectors, fn {m, b} -> m.decode!(b) end) end,
    "encode all vectors" => fn -> Enum.each(objects, fn {m, o} -> m.encode(o) end) end,
    "encode messages.sendMessage" => fn -> Telixir.TL.Api.encode(send_message) end,
    "decode messages.sendMessage" => fn -> Telixir.TL.Api.decode!(send_message_bytes) end,
    "decode Vector<int> result, 10k" => fn -> Telixir.TL.Api.decode_result!(ids_request, ids) end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
