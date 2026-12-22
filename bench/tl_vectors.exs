# Compare the former per-element decoder loop with the optimized fixed-width paths.
# Run: mix run bench/tl_vectors.exs
# Both implementations validate wire counts and preserve the trailing bytes.
defmodule Bench.VectorBaseline do
  @moduledoc false

  @doc false
  @spec decode(binary(), :double | :bool) :: {[term()], binary()}
  def decode(<<count::little-32, rest::binary>>, kind) do
    decoder = if kind == :double, do: &Telixir.TL.Binary.decode_double!/1, else: &Telixir.TL.Binary.decode_bool!/1
    each(rest, count, decoder, [])
  end

  defp each(rest, 0, _decoder, acc), do: {:lists.reverse(acc), rest}

  defp each(binary, count, decoder, acc) do
    {item, rest} = decoder.(binary)
    each(rest, count - 1, decoder, [item | acc])
  end
end

jobs =
  for {kind, values} <- [double: [1.25, -2.5, 0.0], bool: [true, false, true]],
      count <- [10, 10_000],
      implementation <- [:baseline, :optimized],
      into: %{} do
    items = values |> Stream.cycle() |> Enum.take(count)
    bytes = items |> Telixir.TL.Binary.encode_bare_vector(kind) |> IO.iodata_to_binary()

    decode =
      if implementation == :baseline,
        do: &Bench.VectorBaseline.decode/2,
        else: &Telixir.TL.Binary.decode_bare_vector!/2

    # Batch short operations so individual clock ticks cannot dominate the sample.
    repeats = if count == 10, do: 1000, else: 1

    {"#{kind} #{count}, #{implementation}, #{repeats} ops",
     fn ->
       Enum.each(1..repeats, fn _iteration -> decode.(bytes, kind) end)
     end}
  end

Benchee.run(jobs,
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
