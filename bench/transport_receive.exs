# Receiving from the socket: framing the TCP stream into packets
# (Telixir.MTProto.Transport.Intermediate), as Telixir.MTProto.Session.Receiver does for every socket chunk.
#
#     mix run bench/transport_receive.exs
#
# "before" is the previous receiver: `split(buffer <> bytes)` on every chunk, which copies a
# partial frame again for each chunk. "after" is `Intermediate.feed/2`, which keeps a frame's
# chunks in a list and joins them once. Both run in the same VM, in alternation.
#
# Socket chunks are 9,216 bytes: the inet driver's default receive buffer on this machine
# (what `:inet.getopts(socket, [:buffer])` reports for the session's socket).
alias Telixir.MTProto.Transport.Intermediate

frames = fn count, size ->
  for _n <- 1..count,
      do: IO.iodata_to_binary(Intermediate.frame(:crypto.strong_rand_bytes(size)))
end

chunks = fn stream, size ->
  stream
  |> IO.iodata_to_binary()
  |> Stream.unfold(fn
    <<>> -> nil
    bytes when byte_size(bytes) <= size -> {bytes, <<>>}
    bytes -> {binary_part(bytes, 0, size), binary_part(bytes, size, byte_size(bytes) - size)}
  end)
  |> Enum.to_list()
end

before = fn chunks ->
  Enum.reduce(chunks, {<<>>, 0}, fn bytes, {buffer, count} ->
    {:ok, packets, rest} = Intermediate.split(buffer <> bytes)
    {rest, count + length(packets)}
  end)
end

after_fix = fn chunks ->
  Enum.reduce(chunks, {<<>>, 0}, fn bytes, {buffer, count} ->
    {:ok, packets, next} = Intermediate.feed(buffer, bytes)
    {next, count + length(packets)}
  end)
end

cases = %{
  "1 MiB frame, 9 KiB chunks" => chunks.(frames.(1, 1_048_576), 9_216),
  "128 KiB frame, 9 KiB chunks" => chunks.(frames.(1, 131_072), 9_216),
  "1 MiB frame, 64 KiB chunks" => chunks.(frames.(1, 1_048_576), 65_536),
  "100 x 300 B frames, 9 KiB chunks" => chunks.(frames.(100, 300), 9_216),
  "100 x 1 KiB frames, 700 B chunks" => chunks.(frames.(100, 1_024), 700)
}

# Both must frame the same packets.
for {name, input} <- cases do
  {_rest, count} = before.(input)
  {<<>>, ^count} = after_fix.(input)
  IO.puts("#{name}: #{length(input)} chunks, #{count} packet(s)")
end

jobs =
  for {name, input} <- cases, {label, fun} <- [before: before, after: after_fix], into: %{} do
    {"#{name} - #{label}", fn -> fun.(input) end}
  end

Benchee.run(jobs,
  time: 2,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
