defmodule Telixir.Client.Text.UTF16 do
  @moduledoc """
  Telegram counts entity offsets and lengths in UTF-16 code units. These functions count them
  on UTF-8 binaries directly, without converting: each byte that starts a character counts 1,
  and a 4-byte character (outside the Basic Multilingual Plane, like most emoji) counts 2.
  ASCII, the common case, goes 7 bytes at a time (a 56-bit word stays a small integer;
  64 bits would be a heap bignum on every step).
  """

  import Bitwise

  @high_bits 0x80808080808080

  @doc """
  The length of `text` in UTF-16 code units.

  ## Examples

      iex> Telixir.Client.Text.UTF16.length("abc")
      3
      iex> Telixir.Client.Text.UTF16.length("é👍")
      3

  """
  @spec length(binary()) :: non_neg_integer()
  def length(text), do: count(text, 0)

  defp count(<<word::56, rest::binary>>, n) when (word &&& @high_bits) == 0,
    do: count(rest, n + 7)

  defp count(<<byte, rest::binary>>, n) when byte < 0x80, do: count(rest, n + 1)
  defp count(<<byte, rest::binary>>, n) when byte < 0xC0, do: count(rest, n)
  defp count(<<byte, rest::binary>>, n) when byte < 0xF0, do: count(rest, n + 1)
  defp count(<<_byte, rest::binary>>, n), do: count(rest, n + 2)
  defp count(<<>>, n), do: n

  @doc """
  The number of bytes of `text` that hold its first `units` UTF-16 code units (all of it when
  it's shorter). A unit count that ends inside a character's surrogate pair includes it.

  ## Examples

      iex> Telixir.Client.Text.UTF16.bytes("a👍b", 3)
      5

  """
  @spec bytes(binary(), non_neg_integer()) :: non_neg_integer()
  def bytes(text, units), do: skip(text, units, 0)

  # Every clause matches the binary first, so the compiler keeps one match context for the
  # whole walk instead of a sub-binary per step.
  defp skip(<<word::56, rest::binary>>, units, acc)
       when units >= 7 and (word &&& @high_bits) == 0,
       do: skip(rest, units - 7, acc + 7)

  defp skip(<<byte, rest::binary>>, units, acc) when units > 0 and byte < 0x80,
    do: skip(rest, units - 1, acc + 1)

  defp skip(<<byte, _two, rest::binary>>, units, acc) when units > 0 and byte < 0xE0,
    do: skip(rest, units - 1, acc + 2)

  defp skip(<<byte, _two, _three, rest::binary>>, units, acc) when units > 0 and byte < 0xF0,
    do: skip(rest, units - 1, acc + 3)

  defp skip(<<_four::binary-size(4), rest::binary>>, units, acc) when units > 0,
    do: skip(rest, units - 2, acc + 4)

  # The end, or a cut-off character at the end (not valid UTF-8): kept whole.
  defp skip(rest, units, acc) when units > 0, do: acc + byte_size(rest)
  defp skip(_rest, _units, acc), do: acc

  @doc """
  The part of `text` from UTF-16 unit `offset`, `length` units long.

  ## Examples

      iex> Telixir.Client.Text.UTF16.slice("👍 ok", 3, 2)
      "ok"

  """
  @spec slice(binary(), non_neg_integer(), non_neg_integer()) :: binary()
  def slice(text, offset, length) do
    start = bytes(text, offset)
    rest = binary_part(text, start, byte_size(text) - start)
    binary_part(rest, 0, bytes(rest, length))
  end
end
