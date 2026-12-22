defmodule Telixir.MTProto.Vectors do
  @moduledoc """
  Reads `test/fixtures/crypto_vectors.txt` (see `crypto_vectors.py`) and
  `obfuscation_vectors.txt` (see `obfuscation_vectors.py`).
  """

  @fixtures Path.expand("../fixtures", __DIR__)

  @doc """
  The decoded fields of every line of `kind`. Fields are separated by single spaces, so an
  empty field (an empty password, say) keeps its place.
  """
  @spec read(String.t(), String.t()) :: [[binary()]]
  def read(kind, file \\ "crypto_vectors.txt") do
    lines =
      @fixtures
      |> Path.join(file)
      |> File.stream!()
      |> Stream.map(&fields/1)

    for [^kind | fields] <- lines, do: Enum.map(fields, &Base.decode16!(&1, case: :lower))
  end

  defp fields(line) do
    line
    |> String.trim_trailing()
    |> String.split(" ")
  end
end
