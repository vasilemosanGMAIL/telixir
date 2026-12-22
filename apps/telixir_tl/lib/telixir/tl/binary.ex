defmodule Telixir.TL.Binary do
  @moduledoc """
  TL primitive types on the wire (all little-endian, 4-byte aligned).

  | TL type | Elixir value |
  |---|---|
  | `int`, `long` | signed integer (32 / 64 bit) |
  | `double` | float |
  | `int128`, `int256` | 16 / 32 byte binary (nonces are bytes, not numbers) |
  | `string`, `bytes` | binary |
  | `Bool` | `true` / `false` |
  | `Vector<T>` | list |

  Encoders return iodata and raise on values of the wrong type; integers that don't fit are
  truncated to the field width, like any bitstring construction.

  Decoders take a binary and return `{value, rest}`. Their specs describe input that decodes;
  any other binary raises `Telixir.TL.DecodeError`; `Telixir.TL.Api.decode/1` and friends turn that into an `{:error, _}` tuple.

  ## Decoded strings don't keep their packet alive

  A decoded `string`/`bytes` never holds on to much more memory than its own size, so callers
  can keep any part of a decoded object (a message text, a `raw` map) without copying it:

    * up to 64 bytes, the runtime already copies it (a heap binary)
    * when it's at least half of the binary it was cut from, it stays a slice of it: the
      parts of a file download, for example, cost no copy
    * otherwise (a message text in a history page, a thumbnail among 100 messages) it's
      copied: a slice would keep the whole answer alive, through GCs, messages to other
      processes and ETS alike

  The copy costs a few percent of decoding a page of messages (`bench/tl_retention.exs`).
  """

  @vector_id 0x1CB5C415
  @bool_true 0x997275B5
  @bool_false 0xBC799737
  @long_string 254
  @max_string_size 0xFFFFFF
  @max_inflated 16 * 1024 * 1024
  # The process dictionary key of the process's inflate stream (gunzip!/2).
  @inflate_stream {__MODULE__, :inflate_stream}
  # The largest binary the runtime keeps on the process heap (ERL_ONHEAP_BIN_LIMIT).
  @heap_binary 64

  @typedoc """
  A vector element type: a primitive, or (for objects) the function that encodes one element
  to iodata or decodes one element to `{value, rest}`.
  """
  @type kind ::
          :int
          | :long
          | :double
          | :int128
          | :int256
          | :string
          | :bytes
          | :bool
          | (term() -> iodata())
          | (binary() -> {term(), binary()})

  @doc """
  Encodes a TL `string`/`bytes`: a 1-byte length (or `254` and a 3-byte length), the data, and
  zero padding to a multiple of 4.

  ## Examples

      iex> Telixir.TL.Binary.encode_string("hi") |> IO.iodata_to_binary()
      <<2, ?h, ?i, 0>>

  """
  @spec encode_string(binary()) :: nonempty_binary() | [binary(), ...]
  def encode_string(value) when is_binary(value) and byte_size(value) < @long_string do
    size = byte_size(value)
    padding = padding(size + 1)
    <<size, value::binary, 0::size(padding)-unit(8)>>
  end

  def encode_string(value) when is_binary(value) and byte_size(value) <= @max_string_size do
    size = byte_size(value)
    padding = padding(size)
    [<<@long_string, size::little-24>>, value, <<0::size(padding)-unit(8)>>]
  end

  @doc """
  Decodes a TL `string`/`bytes`.

  ## Examples

      iex> Telixir.TL.Binary.decode_string!(<<2, ?h, ?i, 0, 7>>)
      {"hi", <<7>>}

  """
  @spec decode_string!(nonempty_binary()) :: {binary(), binary()}
  # The padding is matched in the same pattern: rem(3 * n, 4) is padding/1 of n (the bytes so
  # far), as an expression a binary pattern accepts. Two calls fewer per string.
  def decode_string!(
        <<size, value::binary-size(size), _pad::binary-size(rem(3 * (size + 1), 4)),
          rest::binary>>
      )
      when size < @long_string,
      do: {own(value), rest}

  def decode_string!(
        <<@long_string, size::little-24, value::binary-size(size),
          _pad::binary-size(rem(3 * size, 4)), rest::binary>>
      ),
      do: {own(value), rest}

  def decode_string!(_binary), do: malformed!()

  @doc "Encodes a TL `Bool`."
  @spec encode_bool(boolean()) :: <<_::32>>
  def encode_bool(true), do: <<@bool_true::little-32>>
  def encode_bool(false), do: <<@bool_false::little-32>>

  @doc "Decodes a TL `Bool`."
  @spec decode_bool!(<<_::32, _::_*8>>) :: {boolean(), binary()}
  def decode_bool!(<<@bool_true::little-32, rest::binary>>), do: {true, rest}
  def decode_bool!(<<@bool_false::little-32, rest::binary>>), do: {false, rest}
  def decode_bool!(_binary), do: malformed!()

  @doc "Decodes a TL `int` (signed 32 bit)."
  @spec decode_int!(<<_::32, _::_*8>>) :: {integer(), binary()}
  def decode_int!(<<value::little-signed-32, rest::binary>>), do: {value, rest}
  def decode_int!(_binary), do: malformed!()

  @doc "Decodes a TL `long` (signed 64 bit)."
  @spec decode_long!(<<_::64, _::_*8>>) :: {integer(), binary()}
  def decode_long!(<<value::little-signed-64, rest::binary>>), do: {value, rest}
  def decode_long!(_binary), do: malformed!()

  @doc "Decodes a TL `double`."
  @spec decode_double!(<<_::64, _::_*8>>) :: {float(), binary()}
  def decode_double!(<<value::little-float-64, rest::binary>>), do: {value, rest}
  def decode_double!(_binary), do: malformed!()

  @doc "Encodes a TL `int128` from a 16-byte binary (any other size raises)."
  @spec encode_int128(<<_::128>>) :: <<_::128>>
  def encode_int128(<<_nonce::128>> = value), do: value

  @doc "Encodes a TL `int256` from a 32-byte binary (any other size raises)."
  @spec encode_int256(<<_::256>>) :: <<_::256>>
  def encode_int256(<<_nonce::256>> = value), do: value

  @doc "Decodes a TL `int128` as a 16-byte binary."
  @spec decode_int128!(<<_::128, _::_*8>>) :: {<<_::128>>, binary()}
  def decode_int128!(<<value::binary-16, rest::binary>>), do: {value, rest}
  def decode_int128!(_binary), do: malformed!()

  @doc "Decodes a TL `int256` as a 32-byte binary."
  @spec decode_int256!(<<_::256, _::_*8>>) :: {<<_::256>>, binary()}
  def decode_int256!(<<value::binary-32, rest::binary>>), do: {value, rest}
  def decode_int256!(_binary), do: malformed!()

  @doc """
  Encodes a boxed `Vector<T>` (with the vector constructor id).

  ## Examples

      iex> Telixir.TL.Binary.encode_vector([1, -1], :int) |> IO.iodata_to_binary()
      <<0x15, 0xC4, 0xB5, 0x1C, 2::little-32, 1::little-32, -1::little-32>>

  """
  @spec encode_vector([term()], kind()) :: iodata()
  def encode_vector(items, kind) when is_list(items) do
    header = <<@vector_id::little-32, length(items)::little-32>>
    encode_items(items, kind, header)
  end

  @doc """
  Encodes a bare `vector<T>` (count and items, no constructor id).
  """
  @spec encode_bare_vector([term()], kind()) :: iodata()
  def encode_bare_vector(items, kind) when is_list(items),
    do: encode_items(items, kind, <<length(items)::little-32>>)

  @doc """
  Decodes a boxed `Vector<T>`.

  Fixed-size items are cut as one slice and read with a binary comprehension, which is the
  fastest shape on the BEAM (see `bench/`).
  """
  @spec decode_vector!(binary(), kind()) :: {[term()], binary()}
  def decode_vector!(<<@vector_id::little-32, count::little-32, rest::binary>>, kind),
    do: decode_items!(rest, count, kind)

  def decode_vector!(_binary, _kind), do: malformed!()

  @doc "Decodes a bare `vector<T>` (count and items, no constructor id)."
  @spec decode_bare_vector!(binary(), kind()) :: {[term()], binary()}
  def decode_bare_vector!(<<count::little-32, rest::binary>>, kind),
    do: decode_items!(rest, count, kind)

  def decode_bare_vector!(_binary, _kind), do: malformed!()

  @doc """
  Inflates a `gzip_packed` payload, stopping once the output passes `limit` bytes (default
  16 MB, the largest packet the transport accepts), so a small payload can't expand into
  gigabytes.

  Raises `Telixir.TL.DecodeError` with reason `:bad_gzip` when the data isn't valid gzip, and
  `:gzip_too_large` past the limit.

  Each process keeps one inflate stream (in its process dictionary) and resets it after each
  payload, instead of opening a new one: on a new stream the first inflate of a page of
  history took 37 to 40 µs about half of the time, against 12 µs on a kept one
  (`bench/tl_gunzip.exs`). The stream holds about 40 KB of native memory (zlib's
  32 KB window and its state) until the process exits. A stream that fails to reset is dropped
  and the next call opens a new one.

  ## Examples

      iex> "hello" |> :zlib.gzip() |> Telixir.TL.Binary.gunzip!()
      "hello"

      iex> :binary.copy(<<0>>, 100) |> :zlib.gzip() |> Telixir.TL.Binary.gunzip!(99)
      ** (Telixir.TL.DecodeError) gzip_packed payload inflates past the size limit

  """
  @spec gunzip!(binary(), pos_integer()) :: binary()
  def gunzip!(packed, limit \\ @max_inflated) when is_binary(packed) do
    stream = inflate_stream()

    try do
      inflate(stream, :zlib.safeInflate(stream, packed), [], 0, limit)
    rescue
      ErlangError -> reraise Telixir.TL.DecodeError, [reason: :bad_gzip], __STACKTRACE__
    after
      reset(stream)
    end
  end

  defp inflate_stream do
    case Process.get(@inflate_stream) do
      nil ->
        stream = :zlib.open()
        # Window bits 31 = 15 + 16: a gzip header and trailer around a deflate stream.
        :ok = :zlib.inflateInit(stream, 31)
        Process.put(@inflate_stream, stream)
        stream

      stream ->
        stream
    end
  end

  # Back to a fresh state for the next payload, whatever this one did (finished, failed, went
  # past the limit). A stream zlib won't reset (in practice, a closed one) is dropped: the
  # runtime frees it with its last reference.
  defp reset(stream) do
    :zlib.inflateReset(stream)
  rescue
    ErlangError -> Process.delete(@inflate_stream)
  end

  defp inflate(stream, {status, output}, acc, size, limit) do
    total = size + IO.iodata_length(output)

    cond do
      total > limit -> raise Telixir.TL.DecodeError, reason: :gzip_too_large
      status == :finished -> IO.iodata_to_binary([acc | output])
      true -> inflate(stream, :zlib.safeInflate(stream, []), [acc | output], total, limit)
    end
  end

  @doc "Raises `Telixir.TL.DecodeError` with reason `:malformed`."
  @spec malformed!() :: no_return()
  def malformed!, do: raise(Telixir.TL.DecodeError, reason: :malformed)

  defp encode_items(items, encoder, header) when is_function(encoder, 1),
    do: [header | Enum.map(items, encoder)]

  defp encode_items(items, :int, header), do: for(x <- items, into: header, do: <<x::little-32>>)
  defp encode_items(items, :long, header), do: for(x <- items, into: header, do: <<x::little-64>>)

  defp encode_items(items, :double, header),
    do: for(x <- items, into: header, do: <<x::little-float-64>>)

  defp encode_items(items, :int128, header),
    do: for(x <- items, into: header, do: encode_int128(x))

  defp encode_items(items, :int256, header),
    do: for(x <- items, into: header, do: encode_int256(x))

  defp encode_items(items, :bool, header), do: for(x <- items, into: header, do: encode_bool(x))
  defp encode_items(items, _string, header), do: [header | Enum.map(items, &encode_string/1)]

  defp decode_items!(binary, count, decoder) when is_function(decoder, 1),
    do: each!(binary, count, decoder, [])

  defp decode_items!(binary, count, :int), do: fixed!(binary, count * 4, &ints/1)
  defp decode_items!(binary, count, :long), do: fixed!(binary, count * 8, &longs/1)
  defp decode_items!(binary, count, :int128), do: fixed!(binary, count * 16, &int128s/1)
  defp decode_items!(binary, count, :int256), do: fixed!(binary, count * 32, &int256s/1)
  defp decode_items!(binary, count, :double), do: fixed!(binary, count * 8, &doubles/1)
  defp decode_items!(binary, count, :bool), do: fixed!(binary, count * 4, &bools/1)
  defp decode_items!(binary, count, _string), do: each!(binary, count, &decode_string!/1, [])

  defp fixed!(binary, size, reader) when byte_size(binary) >= size do
    {body, rest} = :erlang.split_binary(binary, size)
    {reader.(body), rest}
  end

  defp fixed!(_short, _size, _reader), do: malformed!()

  defp ints(body), do: for(<<x::little-signed-32 <- body>>, do: x)
  defp longs(body), do: for(<<x::little-signed-64 <- body>>, do: x)
  defp int128s(body), do: for(<<x::binary-16 <- body>>, do: x)
  defp int256s(body), do: for(<<x::binary-32 <- body>>, do: x)

  defp doubles(body) do
    values = for <<x::little-float-64 <- body>>, do: x
    # Float patterns skip non-finite IEEE values in a comprehension. Refuse those rather
    # than returning fewer elements than the wire count promised.
    if length(values) * 8 == byte_size(body), do: values, else: malformed!()
  end

  defp bools(body) do
    for <<id::little-32 <- body>> do
      case id do
        @bool_true -> true
        @bool_false -> false
        _invalid -> malformed!()
      end
    end
  end

  defp each!(rest, 0, _decoder, acc), do: {:lists.reverse(acc), rest}

  defp each!(binary, count, decoder, acc) do
    {item, rest} = decoder.(binary)
    each!(rest, count - 1, decoder, [item | acc])
  end

  defp padding(size), do: rem(4 - rem(size, 4), 4)

  # Up to 64 bytes the match already made a heap binary. Past that, a slice that is less than
  # half of its parent would pin the parent: copy it (see the moduledoc).
  defp own(value) when byte_size(value) <= @heap_binary, do: value

  defp own(value) do
    if :binary.referenced_byte_size(value) > 2 * byte_size(value),
      do: :binary.copy(value),
      else: value
  end
end
