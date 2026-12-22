# What Telixir.MTProto.Transport costs per packet, both ways, on the session's hot path: the plain
# transport (what it adds over the bare Intermediate framing it replaced), obfuscated and
# padded (MTProxy dd), and fake-TLS (MTProxy ee: padded, in TLS records).
#
#     mix run bench/transport.exs
#
# Packets of 128 bytes (a typical request) and 512 KiB (an upload part), shaped as the session
# sends them. Sending is the
# framing; receiving is `receive/2` on the bytes, then `unpad/2` on the split packets, as
# Telixir.MTProto.Session.Receiver runs them.
alias Telixir.MTProto.Transport
alias Telixir.MTProto.Transport.Intermediate

opts = [dc: 2]
{_header, plain} = Transport.start(nil, opts)
{_header, obfuscated} = Transport.start(nil, Keyword.put(opts, :obfuscated, true))
{_header, padded} = Transport.start({:mtproxy, ~c"proxy", 443, <<0xDD, 1::128>>}, opts)
{_header, tls} = Transport.start({:mtproxy, ~c"proxy", 443, <<0xEE, 1::128, "a.b">>}, opts)

receive_one = fn transport, bytes ->
  {:ok, plain, _transport} = Transport.receive(transport, bytes)
  Transport.unpad(transport, [plain])
end

for {label, size} <- [{"128 B", 128}, {"512 KiB", 512 * 1024}] do
  # As Telixir.MTProto.EncryptedMessage.encrypt/4 returns it: key id, message key, 16 KiB chunks.
  chunks =
    for _n <- 1..max(div(size, 16_384), 1), do: :crypto.strong_rand_bytes(min(size, 16_384))

  packet = [<<1::64>>, <<2::128>> | chunks]
  # An encrypted message's shape (24-byte header, whole blocks), so unpad finds its end.
  received = :crypto.strong_rand_bytes(24 + 16 * div(size, 16))
  # The same bytes in 16 KiB records, as a server sends them.
  records =
    for <<part::binary-size(16_384) <- received>>,
      into: <<>>,
      do: <<23, 3, 3, 16_384::16, part::binary>>

  whole = div(byte_size(received), 16_384) * 16_384
  tail = binary_part(received, whole, byte_size(received) - whole)
  in_records = records <> <<23, 3, 3, byte_size(tail)::16, tail::binary>>

  IO.puts("\n## #{label}")

  Benchee.run(
    %{
      "send: bare Intermediate.frame" => fn -> Intermediate.frame(packet) end,
      "send: plain" => fn -> Transport.frame(plain, packet) end,
      "send: obfuscated" => fn -> Transport.frame(obfuscated, packet) end,
      "send: padded (MTProxy dd)" => fn -> Transport.frame(padded, packet) end,
      "send: fake-TLS (MTProxy ee)" => fn -> Transport.frame(tls, packet) end,
      "receive: plain" => fn -> receive_one.(plain, received) end,
      "receive: obfuscated" => fn -> receive_one.(obfuscated, received) end,
      "receive: padded (MTProxy dd)" => fn -> receive_one.(padded, received) end,
      "receive: fake-TLS (MTProxy ee)" => fn -> receive_one.(tls, in_records) end
    },
    time: 2,
    memory_time: 0.5,
    warmup: 0.5,
    print: [fast_warning: false, configuration: false]
  )
end
