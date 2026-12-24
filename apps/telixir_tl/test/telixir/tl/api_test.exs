defmodule Telixir.TL.ApiTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Telixir.TL.Api

  alias Telixir.TL.Api
  alias Telixir.TL.Binary
  alias Telixir.TL.Generators
  alias Telixir.TL.MTProto

  @schema_dir Path.expand("../../../schema", __DIR__)
  @vectors Path.expand("../../fixtures/telethon_vectors.txt", __DIR__)

  test "layer/0 matches the vendored schema" do
    assert Api.layer() == 232
  end

  describe "Telethon vectors" do
    # Objects serialised by Telethon (see test/support/telethon_vectors.py). Decoding then
    # re-encoding each one must give back the same bytes.
    test "decode and re-encode byte for byte" do
      vectors = read_vectors()
      assert length(vectors) > 1900

      for {schema, name, bytes} <- vectors do
        assert {:ok, %{_: decoded_name} = object} = schema.decode(bytes), name
        assert Atom.to_string(decoded_name) == name
        assert encode(schema, object) == bytes, name
      end
    end
  end

  describe "every combinator round-trips" do
    for {schema, file} <- [
          {Api, "telegram_api.tl"},
          {MTProto, "mtproto_api.tl"}
        ] do
      @tag timeout: 300_000
      property "#{inspect(schema)}" do
        index =
          Generators.index(unquote(schema), Path.join(@schema_dir, unquote(file)))

        for combinator <- Map.values(index.by_name) do
          check all object <- Generators.object(combinator, index), max_runs: 3 do
            bytes = encode(unquote(schema), object)
            assert unquote(schema).decode(bytes) == {:ok, object}
          end
        end
      end
    end
  end

  describe "decode_result/2" do
    test "decodes Vector<int> results and unwraps invokeWithLayer/initConnection" do
      ids =
        [5, 6]
        |> Binary.encode_vector(:int)
        |> IO.iodata_to_binary()

      call = %{_: :"contacts.getContactIDs", hash: 0}
      assert Api.decode_result(call, ids) == {:ok, [5, 6]}

      wrapped = %{
        _: :invokeWithLayer,
        layer: Api.layer(),
        query: %{
          _: :initConnection,
          api_id: 1,
          device_model: "test",
          system_version: "test",
          app_version: "0.1",
          system_lang_code: "en",
          lang_pack: "",
          lang_code: "en",
          query: call
        }
      }

      assert Api.decode_result(wrapped, ids) == {:ok, [5, 6]}
    end

    test "Bool results" do
      assert Api.decode_result(
               %{_: :"auth.logOut"},
               Binary.encode_bool(true)
             ) ==
               {:ok, true}
    end
  end

  describe "gzip_packed cut short" do
    # zlib reports no error for gzip data that ends early (gunzip!/2 returns what it got), so
    # what rejects a cut answer is the TL decoder: an object that doesn't fill its bytes
    # exactly is malformed. A cut that keeps all the data (only the trailer, CRC32 and size,
    # or the last deflate byte go) decodes to the whole object. Nothing in between: a cut
    # never decodes to a different object.
    test "a cut answer is rejected, or decodes to the whole object" do
      message = fn id ->
        %{
          _: :message,
          id: id,
          peer_id: %{_: :peerChannel, channel_id: 5},
          date: 1_765_000_000 + id,
          message: "Listing #{id}: 3 rooms, 85 m2",
          entities: [%{_: :messageEntityBold, offset: 0, length: 7}],
          flags: [:post]
        }
      end

      page = %{
        _: :"messages.messages",
        messages: Enum.map(1..20, message),
        topics: [],
        chats: [],
        users: []
      }

      for object <- [message.(7), page] do
        raw = encode(Api, object)
        whole = Api.decode!(raw)
        packed = :zlib.gzip(raw)
        size = byte_size(packed)

        results =
          for cut <- 1..(size - 1) do
            packed
            |> binary_part(0, cut)
            |> gzip_packed()
            |> Api.decode()
          end

        assert Enum.all?(results, &(&1 == {:ok, whole} or match?({:error, _}, &1)))
        # Most cuts lose data; only the last few bytes can go without it.
        kept = Enum.count(results, &(&1 == {:ok, whole}))
        assert kept in 1..9
        all = gzip_packed(packed)
        assert Api.decode(all) == {:ok, whole}
      end
    end
  end

  test "gzip_packed objects one in another: 4 decode, 5 are malformed" do
    raw = encode(Api, %{_: :peerUser, user_id: 7})

    packed = fn times ->
      Enum.reduce(1..times, raw, fn _time, inner ->
        inner
        |> :zlib.gzip()
        |> gzip_packed()
      end)
    end

    four = packed.(4)
    five = packed.(5)
    assert Api.decode(four) == {:ok, %{_: :peerUser, user_id: 7}}
    assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} = Api.decode(five)
    # The refusal leaves nothing behind in the process.
    assert Api.decode(four) == {:ok, %{_: :peerUser, user_id: 7}}
  end

  test "resPQ from Telegram's auth key sample decodes and re-encodes" do
    # https://core.telegram.org/mtproto/samples-auth_key, step 2 (message body only).
    bytes =
      Base.decode16!(
        "6324160551A1143FC7A3666BE4BE54D6890A02DC63248F6748214EAB8A2F4CC876E11974" <>
          "082E9CDB98C80CDA4B00000015C4B51C0300000085FD64DE851D9DD0A5B7F709355FC30B" <>
          "216BE86C022BB4C3"
      )

    fingerprints =
      for hex <- ["85FD64DE851D9DD0", "A5B7F709355FC30B", "216BE86C022BB4C3"] do
        <<value::little-signed-64>> = Base.decode16!(hex)
        value
      end

    assert MTProto.decode(bytes) ==
             {:ok,
              %{
                _: :resPQ,
                nonce: Base.decode16!("51A1143FC7A3666BE4BE54D6890A02DC"),
                server_nonce: Base.decode16!("63248F6748214EAB8A2F4CC876E11974"),
                pq: Base.decode16!("2E9CDB98C80CDA4B"),
                server_public_key_fingerprints: fingerprints
              }}

    assert encode(MTProto, MTProto.decode!(bytes)) == bytes
  end

  defp gzip_packed(data) do
    IO.iodata_to_binary([<<0x3072CFA1::little-32>>, Binary.encode_string(data)])
  end

  defp encode(schema, object) do
    object
    |> schema.encode()
    |> IO.iodata_to_binary()
  end

  defp read_vectors do
    @vectors
    |> File.stream!()
    |> Stream.reject(&String.starts_with?(&1, "#"))
    |> Enum.map(&parse_vector/1)
  end

  defp parse_vector(line) do
    [schema, name, hex] = String.split(line)
    module = if schema == "mtproto", do: MTProto, else: Api
    {module, name, Base.decode16!(hex, case: :lower)}
  end
end
