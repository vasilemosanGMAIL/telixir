defmodule Telixir.MTProto.Transport.Intermediate do
  @moduledoc """
  MTProto's intermediate TCP transport: the client first sends `0xeeeeeeee`, then every packet
  in both directions is a 4-byte little-endian length followed by the payload.

  A 4-byte packet holding a negative number is a transport error from the server (`-404`:
  unknown auth key, `-429`: too many connections, ...).
  """

  @tag <<0xEE, 0xEE, 0xEE, 0xEE>>
  @max_packet 16 * 1024 * 1024
  # Frames from this size on are buffered as a list of chunks (see feed/2). Smaller ones span
  # a chunk or two, where appending is cheaper than keeping a list.
  @chunked 16 * 1024

  @typedoc "A decoded packet: a payload, or a transport error code."
  @type packet :: binary() | {:transport_error, integer()}

  @typedoc """
  Bytes received but not yet a whole packet (`feed/2`): a short rest, or the socket chunks of
  one frame whose length is known, newest first.
  """
  @type buffer ::
          binary()
          | {:frame, total :: pos_integer(), received :: pos_integer(), chunks :: [binary()]}

  @doc "The 4 bytes the client sends once, right after connecting."
  @spec tag() :: <<_::32>>
  def tag, do: @tag

  @doc """
  Frames one payload.

  ## Examples

      iex> Telixir.MTProto.Transport.Intermediate.frame("abcd") |> IO.iodata_to_binary()
      <<4, 0, 0, 0, "abcd">>

  """
  @spec frame(iodata()) :: nonempty_list(iodata())
  def frame(payload), do: [<<IO.iodata_length(payload)::little-32>>, payload]

  @doc """
  Splits buffered bytes into complete packets and the incomplete rest. Packets larger than
  16 MB are refused with `{:error, :packet_too_large}`.

  ## Examples

      iex> Telixir.MTProto.Transport.Intermediate.split(<<4::little-32, "abcd", 8::little-32, "ef">>)
      {:ok, ["abcd"], <<8, 0, 0, 0, "ef">>}

      iex> Telixir.MTProto.Transport.Intermediate.split(<<4::little-32, -404::little-32>>)
      {:ok, [{:transport_error, -404}], ""}

  """
  @spec split(binary()) :: {:ok, [packet()], binary()} | {:error, :packet_too_large}
  def split(buffer) when is_binary(buffer), do: split(buffer, [])

  @doc """
  Adds `bytes` from the socket to `buffer` (start with `<<>>`): returns the complete packets
  and the new buffer.

  A frame of 16 KB or more, which arrives in many socket chunks (a 1 MB file part comes in
  about a hundred), is kept as the list of its chunks and joined once, when its last byte
  arrives. Appending each chunk to the partial frame instead would copy it again every time:
  quadratic in the frame size (20 ms for 1 MB in 9 KB chunks, against 0.4 ms;
  `bench/transport_receive.exs`). Smaller partial frames are kept as a binary.

  ## Examples

      iex> alias Telixir.MTProto.Transport.Intermediate
      iex> {:ok, [], buffer} = Intermediate.feed(<<>>, <<6::little-32, "ab">>)
      iex> {:ok, [], buffer} = Intermediate.feed(buffer, "cd")
      iex> Intermediate.feed(buffer, "ef")
      {:ok, ["abcdef"], ""}

  """
  @spec feed(buffer(), binary()) :: {:ok, [packet()], buffer()} | {:error, :packet_too_large}
  def feed({:frame, total, received, chunks}, bytes) do
    now = received + byte_size(bytes)

    if now < total do
      {:ok, [], {:frame, total, now, [bytes | chunks]}}
    else
      in_order = :lists.reverse(chunks, [bytes])
      whole = IO.iodata_to_binary(in_order)
      feed(<<>>, whole)
    end
  end

  def feed(<<>>, bytes) do
    split = split(bytes)
    pending(split)
  end

  def feed(rest, bytes) when is_binary(rest) do
    split = split(rest <> bytes)
    pending(split)
  end

  # A rest that starts a large frame waits as a list of chunks. It's copied when it's a small
  # slice of a big binary (the end of a large frame), so it doesn't keep that alive.
  defp pending({:ok, packets, <<size::little-32, _part::binary>> = rest}) when size >= @chunked,
    do: {:ok, packets, {:frame, size + 4, byte_size(rest), [own(rest)]}}

  defp pending(result), do: result

  defp own(rest) do
    if :binary.referenced_byte_size(rest) > 2 * byte_size(rest),
      do: :binary.copy(rest),
      else: rest
  end

  defp split(<<size::little-32, _partial::binary>>, _acc) when size > @max_packet,
    do: {:error, :packet_too_large}

  defp split(<<4::little-32, code::little-signed-32, rest::binary>>, acc) when code < 0,
    do: split(rest, [{:transport_error, code} | acc])

  defp split(<<size::little-32, payload::binary-size(size), rest::binary>>, acc),
    do: split(rest, [payload | acc])

  defp split(<<rest::binary>>, acc), do: {:ok, :lists.reverse(acc), rest}
end
