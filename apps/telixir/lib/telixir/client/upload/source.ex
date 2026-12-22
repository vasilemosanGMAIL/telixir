defmodule Telixir.Client.Upload.Source do
  @moduledoc """
  The bytes of a file to upload (`Telixir.Client.Upload`), as a stream of Telegram-sized parts:
  each part but the last is exactly `part_size/0` bytes, as Telegram wants.

  A file is a path (streamed from disk, never read whole), `{:binary, data, file_name}` for
  bytes already in memory, or `{:stream, enumerable, file_name, size}` for bytes that come in
  chunks of any size (from S3, an HTTP download, ...), cut into parts as they come.
  """

  @part_size 512 * 1024

  @typedoc "A file to upload: a path, bytes with a file name, or a stream of known size."
  @type file ::
          Path.t()
          | {:binary, binary(), String.t()}
          | {:stream, Enumerable.t(), String.t(), non_neg_integer()}

  @doc "The size of one part: 512 KB, Telegram's largest."
  @spec part_size() :: 524_288
  def part_size, do: @part_size

  @doc """
  The file's name, size and parts. An empty file, or a path that isn't a readable regular
  file, is a `:file_invalid` error.
  """
  @spec open(file()) ::
          {:ok, String.t(), pos_integer(), Enumerable.t()} | {:error, Telixir.Error.t()}
  def open({:stream, _enumerable, name, 0}) when is_binary(name), do: empty(name)

  def open({:stream, enumerable, name, size})
      when is_binary(name) and is_integer(size) and size > 0,
      do: {:ok, name, size, stream_chunks(enumerable)}

  def open({:binary, data, name}) when is_binary(data) and is_binary(name) do
    case byte_size(data) do
      0 -> empty(name)
      size -> {:ok, name, size, binary_chunks(data)}
    end
  end

  # The path is the developer's own argument to Telixir.send_photo/4 and friends: sending the
  # file there is the point. A path built from what a user typed must be checked by the app
  # first, as for any File call.
  # sobelow_skip ["Traversal.FileModule"]
  def open(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: 0}} ->
        empty(path)

      {:ok, %File.Stat{type: :regular, size: size}} ->
        {:ok, Path.basename(path), size, File.stream!(path, @part_size)}

      {:ok, %File.Stat{}} ->
        {:error, Telixir.Error.new(:file_invalid, "not a regular file")}

      {:error, reason} ->
        {:error, Telixir.Error.new(:file_invalid, "can't read the file (#{reason})")}
    end
  end

  @doc "The size of `file` in bytes, without reading it."
  @spec size(file()) :: {:ok, non_neg_integer()} | {:error, Telixir.Error.t()}
  def size({:binary, data, _name}) when is_binary(data), do: {:ok, byte_size(data)}
  def size({:stream, _enumerable, _name, size}) when is_integer(size), do: {:ok, size}

  # sobelow_skip ["Traversal.FileModule"]
  def size(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        {:ok, size}

      {:error, reason} ->
        {:error, Telixir.Error.new(:file_invalid, "can't read the file (#{reason})")}
    end
  end

  defp empty(_name), do: {:error, Telixir.Error.new(:file_invalid, "the file is empty")}

  # A stream's chunks, whatever their size, cut into parts. Chunks wait in a list (newest first)
  # with their byte count, and are joined once there's a whole part: each byte is copied once.
  # (Appending each chunk to a binary would copy the waiting bytes again for every chunk: 49x
  # slower for 4 KiB chunks, bench/stream_chunks.exs.)
  defp stream_chunks(enumerable) do
    Stream.transform(
      enumerable,
      fn -> {[], 0} end,
      fn chunk, {waiting, count} -> parts([chunk | waiting], count + IO.iodata_length(chunk)) end,
      &last_part/1,
      fn _waiting -> :ok end
    )
  end

  defp parts(waiting, count) when count < @part_size, do: {[], {waiting, count}}

  defp parts(waiting, count) do
    bytes = joined(waiting)
    cut(bytes, count, [])
  end

  defp cut(<<part::binary-size(@part_size), rest::binary>>, count, done),
    do: cut(rest, count - @part_size, [part | done])

  defp cut(<<>>, 0, done), do: {:lists.reverse(done), {[], 0}}
  defp cut(rest, count, done), do: {:lists.reverse(done), {[rest], count}}

  # Oldest chunk first, as one binary.
  defp joined(waiting) do
    in_order = :lists.reverse(waiting)
    IO.iodata_to_binary(in_order)
  end

  defp last_part({_waiting, 0}), do: {[], {[], 0}}

  defp last_part({waiting, _count}) do
    bytes = joined(waiting)
    {[bytes], {[], 0}}
  end

  defp binary_chunks(data) do
    Stream.unfold(data, fn
      <<>> -> nil
      <<part::binary-size(@part_size), rest::binary>> -> {part, rest}
      last -> {last, <<>>}
    end)
  end
end
