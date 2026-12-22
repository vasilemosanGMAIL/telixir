defmodule Telixir.TL.BinaryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Telixir.TL.Api
  alias Telixir.TL.Binary

  doctest Telixir.TL.Binary

  @fixed_decoders [:decode_int!, :decode_long!, :decode_double!, :decode_int128!, :decode_int256!]

  describe "strings" do
    test "short strings use a 1-byte length and pad to 4 bytes" do
      assert encoded("") == <<0, 0, 0, 0>>
      assert encoded("abc") == <<3, "abc">>
      assert encoded("abcd") == <<4, "abcd", 0, 0, 0>>
      assert encoded(repeat("x", 253)) == <<253>> <> repeat("x", 253) <> <<0, 0>>
    end

    test "strings of 254 bytes or more use 0xFE and a 3-byte length" do
      assert encoded(repeat("y", 254)) == <<254, 254, 0, 0>> <> repeat("y", 254) <> <<0, 0>>
      assert encoded(repeat("z", 256)) == <<254, 0, 1, 0>> <> repeat("z", 256)
    end

    property "round-trip at any length, always 4-byte aligned" do
      check all(value <- binary(max_length: 600), tail <- binary(max_length: 8)) do
        bytes = encoded(value)
        assert rem(byte_size(bytes), 4) == 0
        assert Binary.decode_string!(bytes <> tail) == {value, tail}
      end
    end

    test "truncated data or padding raises" do
      truncated = [<<>>, <<5, "abc">>, <<3, "ab">>, <<254, 10, 0, 0, "short">>, <<255, 0, 0, 0>>]
      long_without_padding = <<254, 254, 0, 0>> <> repeat("y", 254)

      for bad <- [long_without_padding | truncated] do
        assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_string!(bad) end
      end
    end

    test "every length up to past the 253/254 switch: the padding is skipped, never part of rest" do
      for size <- 0..262 do
        value = repeat("p", size)
        bytes = encoded(value)
        assert Binary.decode_string!(bytes <> <<9, 9>>) == {value, <<9, 9>>}, "size #{size}"

        # A padding byte short is a truncated string, not a shorter rest.
        header = if size < 254, do: 1, else: 4

        if byte_size(bytes) > header + size do
          short = binary_part(bytes, 0, byte_size(bytes) - 1)
          assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_string!(short) end
        end
      end
    end

    test "strings longer than 16 MB are refused" do
      too_long = repeat(<<0>>, 0x1000000)
      assert_raise FunctionClauseError, fn -> Binary.encode_string(too_long) end
    end
  end

  describe "decoded strings don't keep their packet alive" do
    test "a long string from a much larger packet is copied out of it" do
      for size <- [65, 253, 254, 4_000] do
        value = repeat("t", size)
        {decoded, _rest} = Binary.decode_string!(encoded(value) <> filler(100_000))

        assert decoded == value
        assert :binary.referenced_byte_size(decoded) == size
      end
    end

    test "a short string is a heap binary already" do
      {decoded, _rest} = Binary.decode_string!(encoded(repeat("s", 64)) <> filler(100_000))
      # Compared with a copy: OTP 27 reports the size of a heap binary in bits.
      copy = :binary.copy(decoded)
      assert :binary.referenced_byte_size(decoded) == :binary.referenced_byte_size(copy)
    end

    test "a string that is most of its packet stays a slice of it (no copy)" do
      packet = encoded(repeat("p", 100_000)) <> filler(1_000)
      {decoded, _rest} = Binary.decode_string!(packet)

      assert byte_size(decoded) == 100_000
      assert :binary.referenced_byte_size(decoded) == byte_size(packet)
    end

    property "a decoded string never keeps more than twice its size alive" do
      check all(
              value <- binary(max_length: 600),
              head <- binary(max_length: 2_000),
              tail <- binary(max_length: 2_000)
            ) do
        skip = byte_size(head)
        {_head, bytes} = :erlang.split_binary(head <> encoded(value) <> tail, skip)
        {decoded, _rest} = Binary.decode_string!(bytes)
        kept = :binary.referenced_byte_size(decoded)

        assert decoded == value
        assert byte_size(decoded) <= 64 or kept <= 2 * byte_size(decoded)
      end
    end

    test "texts inside a page of objects don't pin the page" do
      text = repeat("m", 200)
      page = encoded_page(text)

      assert {:ok, %{texts: [%{text: %{text: first}} | _more]}} = Api.decode(page)
      assert first == text
      assert :binary.referenced_byte_size(first) == 200
    end

    # Telegram packs its big answers (history, differences): the strings come out of the
    # inflated payload, not out of the packet.
    test "texts inside a gzip_packed page don't pin the inflated page" do
      text = repeat("z", 200)
      inflated = encoded_page(text)

      packed =
        inflated
        |> :zlib.gzip()
        |> Binary.encode_string()
        |> then(&to_binary([<<0x3072CFA1::little-32>>, &1]))

      assert byte_size(packed) < byte_size(inflated)
      assert {:ok, %{texts: [%{text: %{text: first}} | _more]}} = Api.decode(packed)
      assert first == text
      assert :binary.referenced_byte_size(first) == 200
    end
  end

  describe "fixed-size primitives" do
    test "decode ints, longs, doubles and nonces" do
      assert Binary.decode_int!(<<-2::little-32, 9>>) == {-2, <<9>>}
      assert Binary.decode_long!(<<-3::little-64>>) == {-3, <<>>}
      assert Binary.decode_double!(<<1.5::little-float-64>>) == {1.5, <<>>}
      nonce128 = repeat(<<1>>, 16)
      nonce256 = repeat(<<2>>, 32)
      assert Binary.decode_int128!(nonce128 <> <<1>>) == {nonce128, <<1>>}
      assert Binary.decode_int256!(nonce256) == {nonce256, <<>>}
    end

    test "short input raises" do
      for fun <- @fixed_decoders do
        assert_raise Telixir.TL.DecodeError, fn -> apply(Binary, fun, [<<1, 2, 3>>]) end
      end
    end

    test "nonces must have the exact size" do
      nonce128 = repeat(<<1>>, 16)
      nonce256 = repeat(<<1>>, 32)
      assert Binary.encode_int128(nonce128) == nonce128
      assert Binary.encode_int256(nonce256) == nonce256
      assert_raise FunctionClauseError, fn -> Binary.encode_int128(nonce128 <> <<1>>) end
      assert_raise FunctionClauseError, fn -> Binary.encode_int256(<<1>>) end
    end

    test "Bool" do
      for value <- [true, false] do
        bytes = Binary.encode_bool(value)
        assert Binary.decode_bool!(bytes) == {value, <<>>}
      end

      assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_bool!(<<0::32>>) end
    end
  end

  describe "vectors" do
    property "boxed vectors of every primitive kind round-trip" do
      check all({kind, items} <- vector_of_kind(), tail <- binary(max_length: 4)) do
        bytes =
          items
          |> Binary.encode_vector(kind)
          |> to_binary()

        assert Binary.decode_vector!(bytes <> tail, kind) == {items, tail}
      end
    end

    property "bare vectors round-trip" do
      check all({kind, items} <- vector_of_kind()) do
        bytes =
          items
          |> Binary.encode_bare_vector(kind)
          |> to_binary()

        assert <<count::little-32, _items::binary>> = bytes
        assert count == length(items)
        assert Binary.decode_bare_vector!(bytes, kind) == {items, <<>>}
      end
    end

    test "vectors of objects use the given encoder and decoder" do
      bytes =
        [1, 2]
        |> Binary.encode_vector(&<<&1>>)
        |> to_binary()

      assert bytes == <<0x1CB5C415::little-32, 2::little-32, 1, 2>>
      assert Binary.decode_vector!(bytes, &decode_byte/1) == {[1, 2], <<>>}
    end

    test "double vectors reject non-finite values in any position" do
      invalid = [0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000001]

      for bits <- invalid, position <- 0..2 do
        values =
          List.insert_at(
            [<<1.25::little-float-64>>, <<-2.5::little-float-64>>],
            position,
            <<bits::little-64>>
          )

        bare = IO.iodata_to_binary([<<3::little-32>> | values])
        boxed = <<0x1CB5C415::little-32, bare::binary>>
        assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_bare_vector!(bare, :double) end
        assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_vector!(boxed, :double) end
      end
    end

    test "fixed double and Bool vectors validate counts, constructors and preserve tails" do
      for kind <- [:double, :bool] do
        assert Binary.decode_bare_vector!(<<0::32, 42>>, kind) == {[], <<42>>}

        assert_raise Telixir.TL.DecodeError, fn ->
          Binary.decode_bare_vector!(<<2::little-32, 0::32>>, kind)
        end
      end

      assert_raise Telixir.TL.DecodeError, fn ->
        Binary.decode_bare_vector!(<<1::little-32, 0::32>>, :bool)
      end

      assert Binary.decode_bare_vector!(<<1::little-32, -0.0::little-float-64, 42>>, :double) ==
               {[-0.0], <<42>>}
    end

    test "a count larger than the data raises" do
      too_few = <<0x1CB5C415::little-32, 3::little-32, 1::little-64>>
      assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_vector!(too_few, :long) end

      assert_raise Telixir.TL.DecodeError, fn ->
        Binary.decode_vector!(<<1::little-32, 0::32>>, :int)
      end

      assert_raise Telixir.TL.DecodeError, fn -> Binary.decode_bare_vector!(<<1, 2>>, :int) end
    end
  end

  describe "gunzip!/2" do
    @stream {Telixir.TL.Binary, :inflate_stream}

    test "inflates and reports bad data" do
      packed = :zlib.gzip("payload")
      assert Binary.gunzip!(packed) == "payload"

      assert_raise Telixir.TL.DecodeError, "gzip_packed payload could not be inflated", fn ->
        Binary.gunzip!("nope")
      end
    end

    test "one stream per process, kept between payloads" do
      assert round_trip_gzip("one") == "one"
      stream = Process.get(@stream)
      assert round_trip_gzip("two") == "two"
      assert Process.get(@stream) == stream

      other = Task.async(fn -> {round_trip_gzip("x"), Process.get(@stream)} end)
      assert {"x", other_stream} = Task.await(other)
      assert other_stream != stream
    end

    test "after bad data, a payload past the limit or a cut one, the next payload inflates" do
      big = :crypto.strong_rand_bytes(100_000)
      packed = :zlib.gzip(big)
      cut = binary_part(packed, 0, div(byte_size(packed), 2))

      failures = [
        fn -> Binary.gunzip!(<<0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0, "not deflate">>) end,
        fn -> Binary.gunzip!(packed, 1_000) end
      ]

      for failure <- failures do
        assert_raise Telixir.TL.DecodeError, failure
        assert Binary.gunzip!(packed) == big
      end

      # A cut payload inflates to what it holds: zlib reports no error when the input ends
      # early (no trailer, or not even a whole header). The stream is reset all the same.
      inflated = Binary.gunzip!(cut)
      assert byte_size(inflated) < byte_size(big)
      assert Binary.gunzip!(<<0x1F>>) == ""
      assert Binary.gunzip!(packed) == big
    end

    test "the limit counts every output chunk: exactly the limit inflates, one byte less raises" do
      # 100 KB of random bytes come out of zlib in several chunks.
      big = :crypto.strong_rand_bytes(100_000)
      packed = :zlib.gzip(big)

      assert Binary.gunzip!(packed, 100_000) == big

      assert_raise Telixir.TL.DecodeError,
                   "gzip_packed payload inflates past the size limit",
                   fn ->
                     Binary.gunzip!(packed, 99_999)
                   end
    end

    test "a wrong checksum or a corrupt body is bad gzip, and the stream is kept" do
      big = :crypto.strong_rand_bytes(100_000)
      packed = :zlib.gzip(big)
      size = byte_size(packed)
      bad_crc = [binary_part(packed, 0, size - 8), <<0::32>>, binary_part(packed, size - 4, 4)]
      half = div(size, 2)
      {head, <<byte, tail::binary>>} = :erlang.split_binary(packed, half)
      flipped = [head, Bitwise.bxor(byte, 0xFF), tail]

      assert Binary.gunzip!(packed) == big
      stream = Process.get(@stream)

      for bad <- [bad_crc, flipped] do
        assert_raise Telixir.TL.DecodeError, "gzip_packed payload could not be inflated", fn ->
          bad
          |> IO.iodata_to_binary()
          |> Binary.gunzip!()
        end

        assert Process.get(@stream) == stream
        assert Binary.gunzip!(packed) == big
      end

      assert_raise Telixir.TL.DecodeError, fn -> Binary.gunzip!(packed, 10) end
      assert Process.get(@stream) == stream
    end

    property "any run of good and bad payloads: each good one inflates to what was packed" do
      payload =
        one_of([
          map(binary(max_length: 70_000), &{:good, &1}),
          map(binary(max_length: 64), &{:bad, "not gzip" <> &1})
        ])

      check all payloads <- list_of(payload, min_length: 1, max_length: 12), max_runs: 50 do
        for {kind, data} <- payloads do
          case kind do
            :good -> assert round_trip_gzip(data) == data
            :bad -> assert_raise Telixir.TL.DecodeError, fn -> Binary.gunzip!(data) end
          end
        end
      end
    end

    test "processes inflating at the same time each use their own stream" do
      tasks =
        for i <- 1..32 do
          Task.async(fn ->
            data = :binary.copy(<<i>>, 50_000 + i)
            results = for _round <- 1..20, do: round_trip_gzip(data)
            {Enum.all?(results, &(&1 == data)), Process.get(@stream)}
          end)
        end

      results = Task.await_many(tasks)
      assert Enum.all?(results, &elem(&1, 0))
      streams = Enum.map(results, &elem(&1, 1))
      assert length(Enum.uniq(streams)) == 32
    end

    test "a stream that can't be reset is dropped, and the next call opens a new one" do
      assert round_trip_gzip("a") == "a"
      stream = Process.get(@stream)
      :zlib.close(stream)

      assert_raise Telixir.TL.DecodeError, fn -> round_trip_gzip("b") end
      assert Process.get(@stream) == nil
      assert round_trip_gzip("c") == "c"
      assert Process.get(@stream) not in [nil, stream]
    end
  end

  defp encoded(value) do
    value
    |> Binary.encode_string()
    |> to_binary()
  end

  defp round_trip_gzip(text) do
    text
    |> :zlib.gzip()
    |> Binary.gunzip!()
  end

  defp to_binary(iodata), do: IO.iodata_to_binary(iodata)
  defp repeat(bytes, count), do: :binary.copy(bytes, count)
  defp filler(size), do: :crypto.strong_rand_bytes(size)

  # A textConcat of 100 links, each with `text`: a page of objects with a long string each.
  defp encoded_page(text) do
    links =
      for id <- 1..100,
          do: %{_: :textUrl, text: %{_: :textPlain, text: text}, url: "u", webpage_id: id}

    %{_: :textConcat, texts: links}
    |> Api.encode()
    |> to_binary()
  end

  defp decode_byte(<<byte, rest::binary>>), do: {byte, rest}

  defp vector_of_kind do
    one_of(fixed_size_vectors() ++ variable_size_vectors())
  end

  defp fixed_size_vectors do
    [
      tuple({constant(:int), list_of(integer(-0x80000000..0x7FFFFFFF))}),
      tuple({constant(:long), list_of(integer(-0x8000000000000000..0x7FFFFFFFFFFFFFFF))}),
      tuple({constant(:int128), list_of(binary(length: 16))}),
      tuple({constant(:int256), list_of(binary(length: 32))})
    ]
  end

  defp variable_size_vectors do
    [
      tuple({constant(:double), list_of(float())}),
      tuple({constant(:string), list_of(binary(max_length: 300), max_length: 4)}),
      tuple({constant(:bytes), list_of(binary(max_length: 10))}),
      tuple({constant(:bool), list_of(boolean())})
    ]
  end
end
