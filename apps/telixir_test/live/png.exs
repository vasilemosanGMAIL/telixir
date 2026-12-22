defmodule LiveSuite.PNG do
  @moduledoc """
  Small valid PNG images for the live suite: Telegram checks that a photo is a real image,
  so the suite draws its own (a colour gradient) instead of shipping image files.
  """

  @signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>

  @doc "A `width` x `height` RGB gradient; `seed` changes its colours."
  @spec gradient(pos_integer(), pos_integer(), non_neg_integer()) :: binary()
  def gradient(width, height, seed \\ 0) do
    header = <<width::32, height::32, 8, 2, 0, 0, 0>>
    pixels = :zlib.compress(rows(width, height, seed))
    IO.iodata_to_binary([@signature, chunk("IHDR", header), chunk("IDAT", pixels), chunk("IEND", "")])
  end

  # Each row: filter byte 0, then RGB pixels.
  defp rows(width, height, seed) do
    for y <- 0..(height - 1), into: <<>> do
      row = for x <- 0..(width - 1), into: <<>>, do: pixel(x, y, seed)
      <<0, row::binary>>
    end
  end

  defp pixel(x, y, seed), do: <<rem(x * 3 + seed, 256), rem(y * 3, 256), rem(x + y + seed * 37, 256)>>

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
end
