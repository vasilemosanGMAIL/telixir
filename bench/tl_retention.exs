# What decoded strings cost and keep alive (Telixir.TL.Binary.decode_string!/1): a page of 100
# messages (with their 100 users), with texts of 40, 200 and 2,000 bytes, and one 512 KiB
# file part.
#
#     mix run bench/tl_retention.exs
#
# A long text cut from a page is copied out of it, so keeping it doesn't keep the page; a file
# part, most of its answer, stays a slice of it. "kept" is what one text kept after decoding
# holds alive (:binary.referenced_byte_size/1).
message = fn id, text ->
  %{
    _: :message,
    id: id,
    peer_id: %{_: :peerUser, user_id: 1_000 + id},
    from_id: %{_: :peerUser, user_id: 42},
    date: 1_765_000_000 + id,
    message: text
  }
end

user = fn id ->
  %{
    _: :user,
    id: 1_000 + id,
    access_hash: 9_000_000 + id,
    first_name: "Name #{id}",
    username: "user_#{id}",
    phone: "31612345#{id}"
  }
end

page = fn text_size ->
  text = String.duplicate("x", text_size)

  %{
    _: :"messages.messages",
    messages: Enum.map(1..100, &message.(&1, text)),
    topics: [],
    chats: [],
    users: Enum.map(1..100, user)
  }
  |> Telixir.TL.Api.encode()
  |> IO.iodata_to_binary()
end

part = %{
  _: :"upload.file",
  type: %{_: :"storage.filePartial"},
  mtime: 0,
  bytes: :crypto.strong_rand_bytes(512 * 1024)
}

inputs = %{
  "page, texts of 40 B" => page.(40),
  "page, texts of 200 B" => page.(200),
  "page, texts of 2,000 B" => page.(2_000),
  "file part, 512 KiB" => part |> Telixir.TL.Api.encode() |> IO.iodata_to_binary()
}

for {name, bytes} <- Enum.sort(inputs) do
  kept =
    case Telixir.TL.Api.decode!(bytes) do
      %{messages: [%{message: text} | _more]} -> :binary.referenced_byte_size(text)
      %{bytes: data} -> :binary.referenced_byte_size(data)
    end

  IO.puts("#{name}: #{byte_size(bytes)} bytes, kept #{kept} bytes")
end

Benchee.run(
  %{"decode" => fn bytes -> Telixir.TL.Api.decode!(bytes) end},
  inputs: inputs,
  time: 5,
  warmup: 1,
  memory_time: 1,
  print: [fast_warning: false]
)
