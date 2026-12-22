defmodule Telixir.Client.Upload do
  @moduledoc """
  Uploads a file to Telegram in parts, for sending as media (`Telixir.Client.Media`).

  The file is read in 512 KB parts (Telegram's largest), and up to 4 parts are saved at once
  from tasks of the caller, on the home DC's media session (`Telixir.Client.DcSession`), so a slow
  uplink holds up the upload, not the account's other requests and updates. A path is
  streamed from disk, never read whole. Files over 10 MB use Telegram's "big file" parts. Telegram keeps the
  parts for a while under a random file id; the `InputFile` returned names them.

  A file is a path, `{:binary, data, file_name}` or `{:stream, enumerable, file_name, size}`
  (`Telixir.Client.Upload.Source`); the upload fails if a stream doesn't give exactly `size`
  bytes.
  """

  alias Telixir.Client.DcSession
  alias Telixir.Client.Upload.Source

  @big_file 10 * 1024 * 1024
  @parallel 4
  # Source.part_size/0, as an attribute for the guard of save_part/2.
  @part_size 512 * 1024
  # 4,000 parts of 512 KB: Telegram's limit for an account without Premium.
  @max_bytes 4_000 * 512 * 1024

  @typedoc "A file to upload: a path, bytes with a file name, or a stream of known size."
  @type file :: Source.file()

  @typedoc "An uploaded file: the TL `InputFile`, its name and size."
  @type uploaded :: %{input: map(), name: String.t(), size: pos_integer()}

  @doc """
  Uploads `file` for `client`; a file over Telegram's limits (2,000 MB, or `:max_size`) is
  refused before anything is sent. Options: `:deadline` (from `Telixir.Client.Requests.deadline/1`),
  `:progress`, a function called with the bytes sent so far and the total after each part,
  and `:parallel`, the parts saved at once (default 4; `bench/upload.exs` compares).
  """
  @spec upload(term(), file(), keyword()) :: {:ok, uploaded()} | {:error, Telixir.Error.t()}
  def upload(client, file, opts) do
    with {:ok, name, size, chunks} <- Source.open(file),
         :ok <- check_size(size, opts[:max_size]),
         job = job(client, size, opts),
         {:ok, handle} <- DcSession.open(client, :home, Keyword.get(opts, :deadline, :infinity)),
         :ok <- save_parts(Map.put(job, :handle, handle), chunks, size) do
      {:ok, %{input: input_file(job, name), name: name, size: size}}
    end
  end

  defp job(client, size, opts) do
    <<id::signed-64>> = :crypto.strong_rand_bytes(8)
    parts = div(size + Source.part_size() - 1, Source.part_size())
    %{client: client, id: id, size: size, parts: parts, big?: size > @big_file, opts: opts}
  end

  defp check_size(size, _max) when size > @max_bytes do
    message = "the file is over 2,000 MB, Telegram's limit (4,000 parts of 512 KB)"
    {:error, Telixir.Error.new(:file_invalid, message)}
  end

  defp check_size(size, max) when is_integer(max) and size > max do
    message = "the file is over #{div(max, 1024 * 1024)} MB, Telegram's limit for it"
    {:error, Telixir.Error.new(:file_invalid, message)}
  end

  defp check_size(_size, _max), do: :ok

  @doc "The size of `file` in bytes, without reading it."
  @spec size(file()) :: {:ok, non_neg_integer()} | {:error, Telixir.Error.t()}
  defdelegate size(file), to: Source

  defp save_parts(job, chunks, size) do
    progress = Keyword.get(job.opts, :progress)

    result =
      chunks
      |> Stream.with_index()
      |> Task.async_stream(&save_part(job, &1),
        max_concurrency: Keyword.get(job.opts, :parallel, @parallel),
        ordered: false,
        timeout: :infinity
      )
      |> Enum.reduce_while(0, fn
        {:ok, {:ok, bytes}}, sent ->
          total = sent + bytes
          {:cont, report(progress, total, size)}

        {:ok, {:error, error}}, _sent ->
          {:halt, {:error, error}}
      end)

    case result do
      {:error, error} ->
        {:error, error}

      ^size ->
        :ok

      sent ->
        {:error, Telixir.Error.new(:file_invalid, "got #{sent} bytes, not the #{size} expected")}
    end
  end

  # A stream that gives more than its size stops at the first part past it, unsent: each
  # part but the last is `Source.part_size/0` bytes, so where a part ends is the bytes so far.
  defp save_part(%{size: size}, {bytes, index})
       when index * @part_size + byte_size(bytes) > size,
       do: {:error, Telixir.Error.new(:file_invalid, "got more than the #{size} bytes expected")}

  defp save_part(job, {bytes, index}) do
    request = part_request(job, index, bytes)
    deadline = Keyword.get(job.opts, :deadline, :infinity)

    case DcSession.invoke_on(job.handle, request, deadline) do
      {:ok, _true} -> {:ok, byte_size(bytes)}
      {:error, error} -> {:error, error}
    end
  end

  defp part_request(%{big?: true} = job, index, bytes) do
    %{
      _: :"upload.saveBigFilePart",
      file_id: job.id,
      file_part: index,
      file_total_parts: job.parts,
      bytes: bytes
    }
  end

  defp part_request(job, index, bytes),
    do: %{_: :"upload.saveFilePart", file_id: job.id, file_part: index, bytes: bytes}

  defp report(nil, sent, _size), do: sent

  defp report(progress, sent, size) do
    _ignored = progress.(sent, size)
    sent
  end

  defp input_file(%{big?: true} = job, name),
    do: %{_: :inputFileBig, id: job.id, parts: job.parts, name: name}

  defp input_file(job, name),
    do: %{_: :inputFile, id: job.id, parts: job.parts, name: name, md5_checksum: ""}
end
