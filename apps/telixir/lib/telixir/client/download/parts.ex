defmodule Telixir.Client.Download.Parts do
  @moduledoc """
  The parts of a download, as a lazy `Stream` (`Telixir.Client.Download`).

  512 KB parts (`upload.getFile`): a multiple of 4 KB that divides 1 MB, so offsets and limits
  meet Telegram's rules and no part crosses a 1 MB boundary. The first part is fetched alone:
  it's where the server redirects (`FILE_MIGRATE_X`) or says the file reference expired, which a
  download from a message renews (`Telixir.Client.Download.Source.renew/4`, within 60 s). The others
  follow, up to `parallel` at once, in order, each within 60 s; with no size known, one after
  another until a short one. A part longer than asked for is an error, and a size known up front
  is checked when the parts end. A redirect or an expired reference after the first part is
  an error too: the download starts over.

  The `:timeout` starts when the stream is first read, not when it's made. Errors raise
  `Telixir.Error` while the stream is read, as streams do.

  The DC's session is found once, before the first part (`Telixir.Client.DcSession.open/3`), and
  again only after a redirect: the parts don't each ask the client for it.

  **CDN.** The first part is asked for with `cdn_supported`. When Telegram answers with
  `upload.fileCdnRedirect`, every part comes from that CDN DC (`Telixir.Client.Download.Cdn`),
  decrypted and checked against the file DC's hashes; one the CDN can't give, or that fails
  its check, comes from the file's DC instead (a `[:telixir, :request, :retry]` event with reason
  `:cdn_fallback`). The other requests to the file's DC go without `cdn_supported`, so they
  get the bytes.
  """

  alias Telixir.Client.DcSession
  alias Telixir.Client.Download.Cdn
  alias Telixir.Client.Download.Source
  alias Telixir.Client.Requests

  @part 512 * 1024
  @part_timeout 60_000
  @references [:file_reference_expired, :file_reference_invalid]

  @typedoc "A download under way: `Telixir.Client.Download` builds it."
  @type job :: %{
          client: term(),
          message: Telixir.Message.t() | nil,
          source: Source.t(),
          timeout: timeout(),
          parallel: pos_integer(),
          progress: (non_neg_integer(), non_neg_integer() | nil -> term()) | nil,
          max_size: pos_integer()
        }

  @doc "The parts of `job`'s file, in order, lazily."
  @spec stream(job()) :: Enumerable.t()
  def stream(%{source: %{inline: bytes}} = job) when is_binary(bytes) do
    reported = report([bytes], job)
    checked(reported, job.source.size)
  end

  def stream(job) do
    parts =
      Stream.flat_map([:first], fn :first ->
        deadline = Requests.deadline(job.timeout)
        first_and_rest(Map.merge(job, %{deadline: deadline, handle: nil, cdn: nil}))
      end)

    parts
    |> report(job)
    |> checked(job.source.size)
  end

  defp first_and_rest(job) do
    case first(job, 2) do
      {:ok, fetched, bytes} -> Stream.concat([bytes], rest(fetched, byte_size(bytes)))
      {:error, error} -> raise error
    end
  end

  # The first part, with the two recoveries that change the whole download: another DC, and a
  # renewed file reference (a download from a message).
  defp first(job, tries) do
    with {:ok, opened} <- opened(job) do
      case fetch_file(opened, 0, true) do
        {:ok, bytes} -> {:ok, opened, bytes}
        {:cdn, redirect} -> via_cdn(opened, redirect)
        {:error, error} when tries > 0 -> redirect(opened, tries, error)
        {:error, error} -> {:error, error}
      end
    end
  end

  defp via_cdn(job, redirect) do
    with {:ok, cdn} <- Cdn.open(job.client, redirect, job.deadline),
         on_cdn = %{job | cdn: cdn},
         {:ok, bytes} <- fetch(on_cdn, 0),
         do: {:ok, on_cdn, bytes}
  end

  defp opened(%{handle: nil} = job) do
    left = Requests.left(job.deadline)
    capped = min(left, @part_timeout)
    deadline = Requests.deadline(capped)

    with {:ok, handle} <- DcSession.open(job.client, job.source.dc, deadline),
         do: {:ok, %{job | handle: handle}}
  end

  defp opened(job), do: {:ok, job}

  defp redirect(job, tries, %Telixir.Error{type: :file_migrate, value: dc}) when is_integer(dc) do
    moved = put_in(job.source.dc, dc)
    first(%{moved | handle: nil}, tries - 1)
  end

  # The renewed source keeps the DC this download is on: one it was redirected to, too.
  defp redirect(%{message: %Telixir.Message{} = message} = job, tries, %Telixir.Error{type: type})
       when type in @references do
    timeout = min(Requests.left(job.deadline), @part_timeout)

    with {:ok, renewed} <- Source.renew(job.client, message, job.source, timeout),
         do: first(%{job | source: %{renewed | dc: job.source.dc}}, tries - 1)
  end

  defp redirect(_job, _tries, error), do: {:error, error}

  # A short first part is the whole file.
  defp rest(_job, got) when got < @part, do: []

  defp rest(%{source: %{size: size}} = job, _got) when is_integer(size) do
    offsets = Stream.iterate(@part, &(&1 + @part))

    offsets
    |> Stream.take_while(&(&1 < size))
    |> Task.async_stream(&fetch(job, &1),
      max_concurrency: job.parallel,
      ordered: true,
      timeout: :infinity
    )
    |> Stream.map(fn
      {:ok, {:ok, bytes}} -> bytes
      {:ok, {:error, error}} -> raise error
    end)
  end

  # Size unknown (some photo sizes): one part after another, until a short one.
  defp rest(job, _got), do: Stream.unfold(@part, &next(job, &1))

  defp next(_job, :done), do: nil

  defp next(job, offset) do
    case fetch(job, offset) do
      {:ok, bytes} when byte_size(bytes) < @part -> {bytes, :done}
      {:ok, bytes} -> {bytes, offset + @part}
      {:error, error} -> raise error
    end
  end

  defp fetch(%{cdn: nil} = job, offset), do: fetch_file(job, offset, false)

  defp fetch(job, offset) do
    case Cdn.fetch(job, offset, @part) do
      {:fallback, error} ->
        fall_back(job, offset, error)

      # A short part ends a file of unknown size. The hashes say the bytes are right, not that
      # none are missing, and a CDN isn't trusted with that: the file's DC sends the last part.
      {:ok, bytes} when job.source.size == nil and byte_size(bytes) < @part ->
        fetch_file(job, offset, false)

      fetched ->
        fetched
    end
  end

  defp fall_back(job, offset, error) do
    :ok = DcSession.retried(job.cdn.handle, %{_: :"upload.getCdnFile"}, :cdn_fallback, error)
    fetch_file(job, offset, false)
  end

  # Only the first request offers a CDN: a redirect anywhere else is an error.
  defp fetch_file(job, offset, cdn?) do
    request = %{
      _: :"upload.getFile",
      cdn_supported: cdn?,
      location: job.source.location,
      offset: offset,
      limit: @part
    }

    timeout = min(Requests.left(job.deadline), @part_timeout)
    deadline = Requests.deadline(timeout)

    case DcSession.invoke_on(job.handle, request, deadline) do
      {:ok, %{_: :"upload.file", bytes: bytes}} when byte_size(bytes) <= @part ->
        {:ok, bytes}

      {:ok, %{_: :"upload.file"}} ->
        {:error, Telixir.Error.new(:protocol, "a part over 512 KB")}

      {:ok, %{_: :"upload.fileCdnRedirect"} = answer} when cdn? ->
        {:cdn, Cdn.redirect(answer)}

      {:ok, %{_: name}} ->
        {:error, Telixir.Error.new(:protocol, "upload.getFile answered #{name}")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp report(parts, %{progress: nil}), do: parts

  defp report(parts, %{progress: progress, source: %{size: size}}) do
    Stream.transform(parts, 0, fn bytes, got ->
      total = got + byte_size(bytes)
      _ignored = progress.(total, size)
      {[bytes], total}
    end)
  end

  # A size known up front: what came back must match it.
  defp checked(parts, nil), do: parts

  defp checked(parts, size) do
    Stream.transform(
      parts,
      fn -> 0 end,
      fn bytes, got -> {[bytes], got + byte_size(bytes)} end,
      fn got -> {total(got, size), got} end,
      fn _got -> :ok end
    )
  end

  defp total(size, size), do: []

  defp total(got, size),
    do: raise(Telixir.Error.new(:protocol, "the file came back with #{got} bytes, not #{size}"))
end
