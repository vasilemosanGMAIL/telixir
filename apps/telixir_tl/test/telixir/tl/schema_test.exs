defmodule Telixir.TL.SchemaTest do
  use ExUnit.Case, async: true

  alias Telixir.TL.Binary
  alias Telixir.TL.Schema
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  doctest Telixir.TL.Schema

  @schema_dir Path.expand("../../../schema", __DIR__)

  # Combinators TDLib adds on top of Telegram's schema, whose ids aren't the CRC32 of the text
  # (legacy renames and TDLib's own `*Prefix` helpers), plus MTProto's historic gzip_packed.
  @known_crc_mismatches ~w(
    ipPortSecret accessPointRule help.configSimple inputPeerPhotoFileLocationLegacy
    inputStickerSetThumbLegacy invokeWithBusinessConnectionPrefix
    invokeWithGooglePlayIntegrityPrefix invokeWithApnsSecretPrefix invokeWithReCaptchaPrefix
    gzip_packed
  )

  describe "parse!/1" do
    test "reads constructors, functions, flags, generics and vectors" do
      text = """
      // a comment
      int ? = Int;
      vector {t:Type} # [ t ] = Vector t;
      user#11111111 flags:# bot:flags.0?true name:flags.1?string ids:Vector<long> = User;

      ---functions---
      invokeWithLayer#da9b0d0d {X:Type} layer:int query:!X = X; // trailing comment
      users.get ids:vector<%User> = Vector<User>;
      ---types---
      pair#22222222 a:int b:bytes = Pair;
      """

      assert [user, invoke, get, pair] = Schema.parse!(text)

      assert %Combinator{name: "user", id: 0x11111111, kind: :constructor, result: "User"} = user

      assert user.params == [
               %Param{name: "flags", type: :flags},
               %Param{name: "bot", type: true, flag: {"flags", 0}},
               %Param{name: "name", type: :string, flag: {"flags", 1}},
               %Param{name: "ids", type: {:vector, :boxed, :long}}
             ]

      assert %Combinator{kind: :function, generics: ["X"], result_type: {:generic, "X"}} = invoke
      assert List.last(invoke.params) == %Param{name: "query", type: {:generic, "X"}}

      assert get.id == get.crc
      assert get.result_type == {:vector, :boxed, {:boxed, "User"}}
      assert get.params == [%Param{name: "ids", type: {:vector, :bare, {:bare, "User"}}}]

      assert %Combinator{kind: :constructor, params: [_a, %Param{type: :bytes}]} = pair
    end

    test "every explicit id in the vendored schemas is the CRC32 of its definition" do
      for file <- ["telegram_api.tl", "mtproto_api.tl"] do
        mismatches =
          @schema_dir
          |> Path.join(file)
          |> File.read!()
          |> Schema.parse!()
          |> Enum.filter(&(&1.id != &1.crc))
          |> Enum.map(& &1.name)

        assert mismatches -- @known_crc_mismatches == [], "#{file}: #{inspect(mismatches)}"
      end
    end
  end

  describe "crc32/1" do
    test "drops flag-only parameters and treats bytes as string, except inside vectors" do
      assert Schema.crc32("a flags:# x:flags.0?true y:bytes = A") ==
               Schema.crc32("a flags:# y:string = A")

      refute Schema.crc32("a y:Vector<bytes> = A") == Schema.crc32("a y:Vector<string> = A")
      assert Schema.crc32("a#1234 {X:Type} q:!X = X") == Schema.crc32("a X:Type q:!X = X")
    end
  end

  describe "generated code" do
    defmodule Tiny do
      @moduledoc false
      use Telixir.TL.Schema,
        layer: 7,
        gzip: true,
        source: """
        boolFalse#bc799737 = Bool;
        boolTrue#997275b5 = Bool;
        point#10000001 x:int y:int = Point;
        emptyShape#10000002 = Shape;
        shape#10000003 flags:# name:flags.0?string closed:flags.1?true points:Vector<Point> tag:flags.2?string note:flags.2?int weight:flags.3?double scores:flags.4?Vector<long> = Shape;
        bag#10000004 flags2:# items:vector<Point> blobs:Vector<bytes> nonce:int128 big:int256 ok:Bool maybe:flags2.0?Bool = Bag;
        wrapper#10000005 inner:%Point raw:point = Wrapper;
        plain#10000006 flags:# n:long d:double = Plain;
        ---functions---
        getShape#20000001 id:long = Shape;
        getIds#20000002 = Vector<long>;
        getPoints#20000003 = Vector<Point>;
        wrap#20000004 {X:Type} layer:int query:!X = X;
        """
    end

    test "layer/0" do
      assert Tiny.layer() == 7
    end

    test "constructors with shared flag bits round-trip" do
      shape = %{
        _: :shape,
        name: "triangle",
        closed: true,
        points: [%{_: :point, x: 1, y: -2}],
        tag: "t",
        note: 5,
        weight: nil,
        scores: [1, -1]
      }

      bytes = encode(shape, Tiny)
      assert <<0x10000003::little-32, 0b10111::little-32, _fields::binary>> = bytes
      assert Tiny.decode(bytes) == {:ok, shape}
    end

    test "absent optional fields decode to nil and flag-only fields to false" do
      bytes = encode(%{_: :shape, points: []}, Tiny)
      assert {:ok, decoded} = Tiny.decode(bytes)

      assert decoded == %{
               _: :shape,
               name: nil,
               closed: false,
               points: [],
               tag: nil,
               note: nil,
               weight: nil,
               scores: nil
             }
    end

    test "bare vectors, bare types, nonces and Bool round-trip" do
      bag = %{
        _: :bag,
        items: [%{_: :point, x: 3, y: 4}],
        blobs: ["", "abc"],
        nonce: :binary.copy(<<1>>, 16),
        big: :binary.copy(<<2>>, 32),
        ok: false,
        maybe: true
      }

      assert round_trip(bag) == bag

      wrapper = %{_: :wrapper, inner: %{_: :point, x: 1, y: 2}, raw: %{_: :point, x: 3, y: 4}}

      assert <<0x10000005::little-32, 1::little-32, 2::little-32, 3::little-32, 4::little-32>> =
               encode(wrapper, Tiny)

      assert round_trip(wrapper) == wrapper

      plain = %{_: :plain, n: 9, d: 0.5}
      assert round_trip(plain) == plain
    end

    test "encode_bare/1 drops the constructor id" do
      assert Tiny.encode_bare(%{_: :point, x: 1, y: 2}) == <<1::little-32, 2::little-32>>
    end

    test "missing required fields or unknown names raise ArgumentError" do
      assert_raise ArgumentError, ~r/cannot encode :point/, fn ->
        Tiny.encode(%{_: :point, x: 1})
      end

      assert_raise ArgumentError, ~r/cannot encode :nope/, fn -> Tiny.encode(%{_: :nope}) end
    end

    test "decode errors" do
      assert {:error, %Telixir.TL.DecodeError{reason: {:unknown_constructor, 0x99}}} =
               Tiny.decode(<<0x99::little-32>>)

      assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} = Tiny.decode(<<1, 2>>)

      assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} =
               Tiny.decode(<<0x10000001::little-32, 1::little-32>>)

      assert {:error, %Telixir.TL.DecodeError{reason: {:trailing_bytes, 1}}} =
               Tiny.decode(<<0x10000002::little-32, 0>>)

      assert_raise Telixir.TL.DecodeError, ~r/unknown TL constructor 0x99/, fn ->
        Tiny.decode!(<<0x99::little-32>>)
      end
    end

    test "decode_prefix/1 returns the bytes after the object" do
      bytes = encode(%{_: :point, x: 1, y: 2}, Tiny)
      assert Tiny.decode_prefix(bytes <> "pad") == {:ok, %{_: :point, x: 1, y: 2}, "pad"}
      assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} = Tiny.decode_prefix(<<1, 2>>)
      truncated = <<0x10000001::little-32, 1::little-32>>
      assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} = Tiny.decode_prefix(truncated)
    end

    test "gzip_packed is inflated wherever an object is expected" do
      point = %{_: :point, x: 1, y: 2}
      bytes = gzip(encode(point, Tiny))
      assert Tiny.decode(bytes) == {:ok, point}

      shape = %{
        _: :shape,
        name: nil,
        closed: false,
        points: [point],
        tag: nil,
        note: nil,
        weight: nil,
        scores: nil
      }

      nested = [<<0x10000003::little-32, 0::32, 0x1CB5C415::little-32, 1::little-32>>, bytes]
      nested_bytes = IO.iodata_to_binary(nested)
      assert Tiny.decode(nested_bytes) == {:ok, shape}

      # Packed inside packed, and two packed points in one packed shape: the process's inflate
      # stream is used again only once the payload around it is inflated.
      twice = gzip(bytes)
      assert Tiny.decode(twice) == {:ok, point}
      two = [<<0x10000003::little-32, 0::32, 0x1CB5C415::little-32, 2::little-32>>, bytes, bytes]

      packed_shape =
        two
        |> IO.iodata_to_binary()
        |> gzip()

      assert Tiny.decode(packed_shape) == {:ok, %{shape | points: [point, point]}}

      assert {:error, %Telixir.TL.DecodeError{reason: :bad_gzip}} =
               Tiny.decode(<<0x3072CFA1::little-32, 3, "bad">>)
    end

    test "decode_result/2 uses the function's result type" do
      ids =
        [1, 2]
        |> Binary.encode_vector(:long)
        |> IO.iodata_to_binary()

      assert Tiny.decode_result(%{_: :getIds}, ids) == {:ok, [1, 2]}
      assert Tiny.decode_result(%{_: :getIds}, gzip(ids)) == {:ok, [1, 2]}

      points =
        [%{_: :point, x: 1, y: 1}]
        |> Binary.encode_vector(&Tiny.encode/1)
        |> IO.iodata_to_binary()

      assert Tiny.decode_result!(%{_: :getPoints}, points) == [%{_: :point, x: 1, y: 1}]

      wrapped = %{_: :wrap, layer: 7, query: %{_: :wrap, layer: 7, query: %{_: :getIds}}}
      assert Tiny.decode_result(wrapped, ids) == {:ok, [1, 2]}

      empty = encode(%{_: :emptyShape}, Tiny)
      assert Tiny.decode_result(%{_: :getShape, id: 1}, empty) == {:ok, %{_: :emptyShape}}

      assert {:error, %Telixir.TL.DecodeError{reason: :malformed}} =
               Tiny.decode_result(%{_: :getIds}, <<1>>)

      assert_raise Telixir.TL.DecodeError, fn ->
        Tiny.decode_result!(%{_: :getIds}, ids <> <<0>>)
      end
    end

    test "function calls decode too (for fake servers in tests)" do
      call = %{_: :wrap, layer: 1, query: %{_: :getShape, id: 5}}
      assert round_trip(call) == call
    end

    test "__names__/0 lists the generated combinators" do
      assert :point in Tiny.__names__()
      refute :boolTrue in Tiny.__names__()
    end

    test "known?/1 tells the schema's constructor ids from others, without decoding" do
      encoded = Tiny.encode(%{_: :getShape, id: 5})
      call = IO.iodata_to_binary(encoded)
      assert Tiny.known?(call)
      assert Tiny.known?(<<0x997275B5::little-32>>)
      refute Tiny.known?(<<0x12345678::little-32, 1, 2, 3, 4>>)
      refute Tiny.known?(<<1, 2>>)
    end
  end

  describe "schema files" do
    defmodule FromFile do
      @moduledoc false
      use Telixir.TL.Schema, file: "../../../schema/mtproto_api.tl", skip: ["dummyHttpWait"]
    end

    test "are read relative to the calling file" do
      assert {:ok, %{_: :pong, msg_id: 1, ping_id: 2}} =
               FromFile.decode(<<0x347773C5::little-32, 1::little-64, 2::little-64>>)

      refute function_exported?(FromFile, :layer, 0)
    end
  end

  describe "invalid schemas fail at compile time" do
    test "duplicate ids" do
      assert_raise ArgumentError, ~r/duplicate TL ids/, fn ->
        compile(DuplicateIds, "a#1 = A;\nb#1 = B;")
      end
    end

    test "bare types without a single constructor" do
      assert_raise ArgumentError, ~r/no single constructor for bare type B/, fn ->
        compile(AmbiguousBare, "b1#1 = B;\nb2#2 = B;\nc#3 x:vector<%B> = C;")
      end
    end

    test "nested vectors" do
      assert_raise ArgumentError, ~r/unsupported nested vector/, fn ->
        compile(NestedVector, "c#3 x:Vector<Vector<int>> = C;")
      end
    end

    test "flag-only fields of a grouped constructor out of bit order" do
      ints = for bit <- 2..31, do: "i#{bit}:flags.#{bit}?int"
      source = "d#13 flags:# b:flags.1?true a:flags.0?true #{Enum.join(ints, " ")} id:long = D;"

      assert_raise ArgumentError, ~r/out of bit order/, fn -> compile(OutOfOrder, source) end
    end
  end

  # Constructors past 32 keys, compiled here so the generator's grouped paths run under test:
  # `wide` is flat once grouped, `huge` still past 32 keys (built from a template), and its
  # flags2 word has no `true` bit.
  describe "constructors past 32 keys" do
    defmodule Grouped do
      @moduledoc false
      use Telixir.TL.Schema,
        source: """
        wide#11 flags:# flags2:# id:long t0:flags.0?true t1:flags.1?true t2:flags.2?true t3:flags.3?true t4:flags.4?true t5:flags.5?true t6:flags.6?true t7:flags.7?true t8:flags.8?true t9:flags.9?true t10:flags.10?true t11:flags.11?true t12:flags.12?true t13:flags.13?true t14:flags.14?true t15:flags.15?true t16:flags.16?true t17:flags.17?true t18:flags.18?true t19:flags.19?true u0:flags2.0?true u1:flags2.1?true o5:flags2.5?int o6:flags2.6?int o7:flags2.7?int o8:flags2.8?int o9:flags2.9?int o10:flags2.10?int o11:flags2.11?int o12:flags2.12?int o13:flags2.13?int o14:flags2.14?int o15:flags2.15?int o16:flags2.16?int = W;
        huge#12 flags:# flags2:# id:long name:string a:flags.0?true b:flags.1?true c:flags.2?true i3:flags.3?int i4:flags.4?int i5:flags.5?int i6:flags.6?int i7:flags.7?int i8:flags.8?int i9:flags.9?int i10:flags.10?int i11:flags.11?int i12:flags.12?int i13:flags.13?int i14:flags.14?int i15:flags.15?int i16:flags.16?int i17:flags.17?int i18:flags.18?int i19:flags.19?int i20:flags.20?int i21:flags.21?int i22:flags.22?int i23:flags.23?int i24:flags.24?int i25:flags.25?int i26:flags.26?int i27:flags.27?int i28:flags.28?int i29:flags.29?int i30:flags.30?int i31:flags.31?int j0:flags2.0?int j1:flags2.1?int j2:flags2.2?int j3:flags2.3?int = H;
        """
    end

    test "a constructor flat once grouped: flags from both words, in bit order" do
      object = %{_: :wide, id: 1, flags: [:u1, :t3, :t0], o7: 70}
      decoded = grouped_round_trip(object)

      assert decoded.flags == [:t0, :t3, :u1]
      assert %{id: 1, o7: 70, o5: nil} = decoded
      assert map_size(decoded) <= 32

      none = grouped_round_trip(%{object | flags: []})
      assert none.flags == []
    end

    test "a constructor still past 32 keys: every key, present fields set, absent ones nil" do
      object = %{_: :huge, id: 2, name: "n", i3: 3, j3: 33, flags: [:c, :a]}
      decoded = grouped_round_trip(object)

      assert decoded.flags == [:a, :c]
      assert %{id: 2, name: "n", i3: 3, j3: 33, i4: nil, j0: nil} = decoded
      # _, flags, id, name, i3..i31, j0..j3
      assert map_size(decoded) == 2 + 2 + 29 + 4
    end

    test "a flag the constructor doesn't have raises when encoding" do
      assert_raise ArgumentError, "wide has no flag :t99", fn ->
        encode(%{_: :wide, id: 1, flags: [:t99]}, Grouped)
      end
    end
  end

  defp encode(object, module) do
    object
    |> module.encode()
    |> IO.iodata_to_binary()
  end

  defp grouped_round_trip(object) do
    object
    |> encode(__MODULE__.Grouped)
    |> __MODULE__.Grouped.decode!()
  end

  defp round_trip(object) do
    object
    |> encode(__MODULE__.Tiny)
    |> __MODULE__.Tiny.decode!()
  end

  defp gzip(bytes) do
    packed =
      bytes
      |> :zlib.gzip()
      |> Binary.encode_string()
      |> IO.iodata_to_binary()

    <<0x3072CFA1::little-32, packed::binary>>
  end

  defp compile(name, source) do
    quoted =
      quote do
        defmodule unquote(name) do
          use Telixir.TL.Schema, source: unquote(source)
        end
      end

    Code.eval_quoted(quoted)
  end
end
