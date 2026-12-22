defmodule Telixir.Client.Upload.SourceTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Upload.Source

  @part 524_288

  test "the part size is Telegram's largest, 512 KB" do
    assert Source.part_size() == @part
  end

  describe "open/1" do
    test "bytes of exactly one part are one part; one byte more is a second part" do
      assert {:ok, "a.bin", @part, one} =
               Source.open({:binary, :binary.copy("x", @part), "a.bin"})

      assert part_sizes(one) == [@part]

      data = :binary.copy("x", @part + 1)
      assert {:ok, "b.bin", size, two} = Source.open({:binary, data, "b.bin"})
      assert size == @part + 1
      assert part_sizes(two) == [@part, 1]
      assert Enum.join(two) == data
    end

    test "a stream's chunks are cut into whole parts" do
      data = :crypto.strong_rand_bytes(256 * 4_096)
      chunks = for <<chunk::binary-size(4_096) <- data>>, do: chunk

      assert {:ok, "plan.pdf", 1_048_576, parts} =
               Source.open({:stream, chunks, "plan.pdf", 1_048_576})

      assert part_sizes(parts) == [@part, @part]
      assert Enum.join(parts) == data
    end

    test "chunks of any size, bigger than a part or uneven, give whole parts and the rest" do
      data = :crypto.strong_rand_bytes(3 * @part + 7)

      for sizes <- [[3 * @part + 7], [@part, @part, @part, 7], [@part + 1, 2 * @part + 6]] do
        chunks = split(data, sizes)
        assert {:ok, _name, _size, parts} = Source.open({:stream, chunks, "a", byte_size(data)})
        assert part_sizes(parts) == [@part, @part, @part, 7]
        assert Enum.join(parts) == data
      end

      # 1,000-byte chunks, then what's left.
      odd =
        split(data, [
          rem(byte_size(data), 1_000) | List.duplicate(1_000, div(byte_size(data), 1_000))
        ])

      assert {:ok, _name, _size, parts} = Source.open({:stream, odd, "a", byte_size(data)})
      assert part_sizes(parts) == [@part, @part, @part, 7]
      assert Enum.join(parts) == data
    end

    test "empty chunks add nothing, and a stream ending on a part's edge has no empty part" do
      data = :crypto.strong_rand_bytes(@part)
      chunks = ["", [], data, "", [[]]]
      assert {:ok, _name, _size, parts} = Source.open({:stream, chunks, "a", @part})
      assert Enum.to_list(parts) == [data]
    end

    test "a stream's chunks may be iodata" do
      assert {:ok, "x.txt", 4, parts} = Source.open({:stream, [["ab", "c"], "d"], "x.txt", 4})
      assert Enum.to_list(parts) == ["abcd"]
    end

    @tag :tmp_dir
    test "empty bytes, an empty stream, a directory and a missing path are invalid",
         %{tmp_dir: dir} do
      missing = Path.join(dir, "missing.bin")

      for file <- [{:binary, "", "a.bin"}, {:stream, [], "a.bin", 0}, dir, missing] do
        assert {:error, %Telixir.Error{type: :file_invalid}} = Source.open(file)
      end
    end

    @tag :tmp_dir
    test "a path is streamed in parts, named by its base name", %{tmp_dir: dir} do
      path = Path.join(dir, "plan.pdf")
      File.write!(path, :binary.copy("x", @part + 10))

      assert {:ok, "plan.pdf", size, parts} = Source.open(path)
      assert size == @part + 10
      assert part_sizes(parts) == [@part, 10]
    end
  end

  describe "size/1" do
    @tag :tmp_dir
    test "of a stream, bytes, a path, and a missing path", %{tmp_dir: dir} do
      path = Path.join(dir, "a.txt")
      File.write!(path, "12345")

      assert Source.size({:stream, [], "a.bin", 42}) == {:ok, 42}
      assert Source.size({:binary, "abc", "a.bin"}) == {:ok, 3}
      assert Source.size(path) == {:ok, 5}
      missing = Path.join(dir, "missing.bin")
      assert {:error, %Telixir.Error{type: :file_invalid}} = Source.size(missing)
    end
  end

  defp split(data, sizes) do
    {chunks, <<>>} =
      Enum.map_reduce(sizes, data, fn size, rest ->
        <<chunk::binary-size(^size), more::binary>> = rest
        {chunk, more}
      end)

    chunks
  end

  defp part_sizes(parts), do: Enum.map(parts, &byte_size/1)
end
