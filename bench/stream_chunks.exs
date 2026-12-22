# Cutting a stream's chunks into 512 KB upload parts (Telixir.Client.Upload.Source), for chunks of
# 4 KiB, 64 KiB and 1 MiB, as HTTP clients and S3 streams give them.
#
#     mix run bench/stream_chunks.exs
#
# "appending" is the earlier way, kept here for comparison: each chunk appended to a binary
# buffer, which copies the waiting bytes again for every chunk.
defmodule Bench.Appending do
  @part 512 * 1024

  def stream(enumerable) do
    Stream.transform(
      enumerable,
      fn -> <<>> end,
      fn chunk, buffer -> parts(buffer <> IO.iodata_to_binary(chunk), []) end,
      fn
        <<>> -> {[], <<>>}
        rest -> {[rest], <<>>}
      end,
      fn _buffer -> :ok end
    )
  end

  defp parts(<<part::binary-size(@part), rest::binary>>, done), do: parts(rest, [part | done])
  defp parts(rest, done), do: {:lists.reverse(done), rest}
end

total = 8 * 1024 * 1024
count = fn parts -> Enum.reduce(parts, 0, &(byte_size(&1) + &2)) end

for chunk <- [4_096, 65_536, 1_048_576] do
  data = :crypto.strong_rand_bytes(chunk)
  chunks = List.duplicate(data, div(total, chunk))
  {:ok, _name, ^total, parts} = Telixir.Client.Upload.Source.open({:stream, chunks, "f", total})
  ^total = count.(parts)
  ^total = count.(Bench.Appending.stream(chunks))

  IO.puts("\n== 8 MiB in #{chunk}-byte chunks")

  Benchee.run(
    %{
      "Source (one copy per byte)" => fn -> count.(parts) end,
      "appending (earlier)" => fn -> count.(Bench.Appending.stream(chunks)) end
    },
    time: 3,
    warmup: 0.5,
    memory_time: 1,
    print: [configuration: false, fast_warning: false]
  )
end
