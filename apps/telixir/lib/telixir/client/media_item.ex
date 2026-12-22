defmodule Telixir.Client.MediaItem do
  # Maps every kind of media file (photo, document, video, voice, audio, and a Telixir.Photo,
  # Telixir.Document or Telixir.Message already on Telegram) to its InputMedia: the count is the
  # kinds it accepts.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  One file of a media send: uploaded (`Telixir.Client.Upload`) and described as the TL `InputMedia`
  Telegram needs: a photo, or a document with its MIME type, file name and, for a video,
  voice note or audio file, what it is. For albums, also registered with
  `messages.uploadMedia`, which stores it and gives the id `sendMultiMedia` wants.

  A `Telixir.Photo` or `Telixir.Document` from a received message (or the message) is already on
  Telegram: it's sent by its id, with nothing uploaded.
  """

  alias Telixir.Client.AlbumProgress
  alias Telixir.Client.MediaOptions
  alias Telixir.Client.Requests
  alias Telixir.Client.Upload

  @typedoc "A file: one to upload, or a photo or document already on Telegram."
  @type file :: Upload.file() | Telixir.Photo.t() | Telixir.Document.t() | Telixir.Message.t()

  @typedoc "What a file is sent as."
  @type kind :: :photo | :document | :video | :voice | :audio

  @typedoc """
  An album item: a file (sent as a photo; one already on Telegram as what it is), or one
  tagged `:photo`, `:video` or `:document`, with its own options or not:
  `{:video, file, duration: 42}`.
  """
  @type item :: file() | {album_kind(), file()} | {album_kind(), file(), keyword()}

  @typedoc "What an album item is sent as."
  @type album_kind :: :photo | :video | :document

  @album_kinds [:photo, :video, :document]

  @mime %{
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".png" => "image/png",
    ".webp" => "image/webp",
    ".gif" => "image/gif",
    ".heic" => "image/heic",
    ".heif" => "image/heic",
    ".pdf" => "application/pdf",
    ".mp4" => "video/mp4",
    ".mov" => "video/quicktime",
    ".webm" => "video/webm",
    ".ogg" => "audio/ogg",
    ".oga" => "audio/ogg",
    ".opus" => "audio/ogg",
    ".mp3" => "audio/mpeg",
    ".m4a" => "audio/mp4",
    ".txt" => "text/plain",
    ".csv" => "text/csv",
    ".zip" => "application/zip"
  }

  @doc """
  Uploads a `{kind, file}` and returns its `InputMedia`. Options: `:spoiler`, `:mime_type`
  and `:file_name` (not photos), `:duration`, `:width`, `:height` and `:supports_streaming`
  (videos), `:title` and `:performer` (audio), `:progress`. A file already on Telegram is
  its `InputMedia` at once.
  """
  @spec upload(term(), {kind(), file()}, keyword(), integer() | :infinity) ::
          {:ok, map()} | {:error, Telixir.Error.t()}
  def upload(_client, {kind, file}, opts, _deadline) when is_struct(file) do
    :ok = check_kind!(file, kind)
    {:ok, existing(file, opts)}
  end

  def upload(client, {kind, file}, opts, deadline) do
    upload_opts = [deadline: deadline, progress: opts[:progress], max_size: max_size(kind)]

    with {:ok, uploaded} <- Upload.upload(client, file, upload_opts) do
      {:ok, input_media(kind, uploaded, opts)}
    end
  end

  # What's already on Telegram goes by its id (the raw object holds its access hash).
  defp existing(%Telixir.Message{media: media}, opts), do: existing(media, opts)

  defp existing(%Telixir.Photo{raw: raw}, opts),
    do: %{_: :inputMediaPhoto, id: input_id(:inputPhoto, raw), spoiler: opts[:spoiler] == true}

  defp existing(%Telixir.Document{raw: raw}, opts),
    do: %{
      _: :inputMediaDocument,
      id: input_id(:inputDocument, raw),
      spoiler: opts[:spoiler] == true
    }

  # Telegram keeps a photo a photo and a document a document: what's already there can only
  # be sent again as what it is. A video, voice note or audio file is a document.
  defp check_kind!(%Telixir.Message{media: media} = message, kind) do
    if is_struct(media, Telixir.Photo) or is_struct(media, Telixir.Document),
      do: check_kind!(media, kind),
      else: raise(ArgumentError, "the message has no photo or document: " <> brief(message))
  end

  defp check_kind!(%Telixir.Photo{raw: %{}}, :photo), do: :ok
  defp check_kind!(%Telixir.Document{raw: %{}}, kind) when kind != :photo, do: :ok

  defp check_kind!(%Telixir.Photo{raw: %{}}, kind),
    do: raise(ArgumentError, "a Telixir.Photo can only be sent again as a photo, not as #{kind}")

  defp check_kind!(%Telixir.Document{raw: %{}}, :photo),
    do: raise(ArgumentError, "a Telixir.Document can't be sent again as a photo")

  defp check_kind!(other, _kind) do
    raise ArgumentError,
          "can only send again a Telixir.Photo or Telixir.Document from a message (or the message), " <>
            "got: " <> brief(other)
  end

  defp brief(term), do: inspect(term, limit: 5, printable_limit: 50)

  defp input_id(type, raw),
    do: %{_: type, id: raw.id, access_hash: raw.access_hash, file_reference: raw.file_reference}

  @doc """
  Uploads and registers each of `items` in the chat `input` (an `InputPeer`), two at a time,
  and returns their `InputMedia` in order, ready for `messages.sendMultiMedia`.
  """
  @spec register_all(term(), map(), [item()], keyword(), integer() | :infinity) ::
          {:ok, [map()]} | {:error, Telixir.Error.t()}
  def register_all(client, input, items, opts, deadline) do
    checked = Enum.map(items, &album_item!/1)
    files = for {_kind, file, _item_opts} <- checked, do: file
    progress = AlbumProgress.new(files, opts[:progress])

    job = %{client: client, input: input, opts: opts, progress: progress, deadline: deadline}
    register_each(job, checked)
  end

  defp register_each(job, checked) do
    result =
      checked
      |> Enum.with_index()
      |> Task.async_stream(&register_one(job, &1), max_concurrency: 2, timeout: :infinity)
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, {:ok, media}}, {:ok, acc} -> {:cont, {:ok, [media | acc]}}
        {:ok, {:error, error}}, _acc -> {:halt, {:error, error}}
      end)

    case result do
      {:ok, media} -> {:ok, Enum.reverse(media)}
      {:error, error} -> {:error, error}
    end
  end

  defp register_one(job, {{kind, file, item_opts}, index}) do
    progress = AlbumProgress.for_file(job.progress, index)
    album_opts = Keyword.put(job.opts, :progress, progress)
    opts = Keyword.merge(album_opts, item_opts)
    register(job.client, job.input, {kind, file}, spoiler_for(kind, opts), job.deadline)
  end

  # The album's :spoiler hides its photos and videos; Telegram has none for documents.
  defp spoiler_for(:document, opts), do: Keyword.delete(opts, :spoiler)
  defp spoiler_for(_kind, opts), do: opts

  # Telegram compresses photos up to 10 MB; bigger images go as documents.
  defp max_size(:photo), do: 10 * 1024 * 1024
  defp max_size(_kind), do: nil

  # In the caller, before any upload: a wrong item is the developer's mistake, raised here
  # rather than crashing an upload task. Each becomes {kind, file, options}.
  defp album_item!({kind, file, item_opts}) when kind in @album_kinds and is_list(item_opts) do
    checked = MediaOptions.validate_item!(kind, item_opts)
    {kind, check_file!(file, kind), checked}
  end

  defp album_item!({kind, file}) when kind in @album_kinds, do: album_item!({kind, file, []})

  defp album_item!(file) when is_struct(file) do
    kind = natural_kind(file)
    {kind, check_file!(file, kind), []}
  end

  defp album_item!(file), do: {:photo, check_file!(file, :photo), []}

  defp natural_kind(%Telixir.Message{media: media}) when is_struct(media), do: natural_kind(media)
  defp natural_kind(%Telixir.Document{}), do: :document
  defp natural_kind(_photo_or_other), do: :photo

  defp check_file!(file, kind) when is_struct(file) do
    :ok = check_kind!(file, kind)
    file
  end

  defp check_file!(file, _kind), do: check_file!(file)

  defp check_file!(file) when is_binary(file), do: file

  defp check_file!({:binary, data, name} = file) when is_binary(data) and is_binary(name),
    do: file

  defp check_file!({:stream, _enumerable, name, size} = file)
       when is_binary(name) and is_integer(size) and size >= 0,
       do: file

  defp check_file!(other) do
    raise ArgumentError,
          "an album item is a file, or one tagged :photo, :video or :document, got: " <>
            inspect(other, limit: 5, printable_limit: 50)
  end

  defp register(client, _input, {_kind, file} = item, opts, deadline) when is_struct(file),
    do: upload(client, item, opts, deadline)

  defp register(client, input, item, opts, deadline) do
    with {:ok, media} <- upload(client, item, opts, deadline) do
      request = %{_: :"messages.uploadMedia", peer: input, media: media}

      case Requests.invoke(client, request, timeout: Requests.left(deadline)) do
        {:ok, stored} -> stored_media(stored, opts)
        {:error, error} -> {:error, error}
      end
    end
  end

  defp stored_media(%{_: :messageMediaPhoto, photo: %{_: :photo} = photo}, opts) do
    id = %{
      _: :inputPhoto,
      id: photo.id,
      access_hash: photo.access_hash,
      file_reference: photo.file_reference
    }

    {:ok, %{_: :inputMediaPhoto, id: id, spoiler: opts[:spoiler] == true}}
  end

  defp stored_media(%{_: :messageMediaDocument, document: %{_: :document} = document}, opts) do
    id = %{
      _: :inputDocument,
      id: document.id,
      access_hash: document.access_hash,
      file_reference: document.file_reference
    }

    {:ok, %{_: :inputMediaDocument, id: id, spoiler: opts[:spoiler] == true}}
  end

  defp stored_media(%{_: name}, _opts),
    do: {:error, Telixir.Error.new(:protocol, "messages.uploadMedia returned #{name}")}

  defp input_media(:photo, uploaded, opts),
    do: %{_: :inputMediaUploadedPhoto, file: uploaded.input, spoiler: opts[:spoiler] == true}

  defp input_media(:document, uploaded, opts) do
    name = opts[:file_name] || uploaded.name

    %{
      _: :inputMediaUploadedDocument,
      file: uploaded.input,
      force_file: true,
      mime_type: opts[:mime_type] || mime_type(name),
      attributes: [%{_: :documentAttributeFilename, file_name: name}]
    }
  end

  defp input_media(kind, uploaded, opts) do
    name = opts[:file_name] || uploaded.name

    %{
      _: :inputMediaUploadedDocument,
      file: uploaded.input,
      spoiler: opts[:spoiler] == true,
      mime_type: opts[:mime_type] || mime_type(name, kind),
      attributes: [attribute(kind, opts), %{_: :documentAttributeFilename, file_name: name}]
    }
  end

  defp attribute(:video, opts) do
    %{
      _: :documentAttributeVideo,
      duration: (opts[:duration] || 0) * 1.0,
      w: opts[:width] || 0,
      h: opts[:height] || 0,
      supports_streaming: opts[:supports_streaming] != false
    }
  end

  defp attribute(:voice, opts),
    do: %{_: :documentAttributeAudio, voice: true, duration: round(opts[:duration] || 0)}

  defp attribute(:audio, opts) do
    tags = for key <- [:title, :performer], opts[key] != nil, into: %{}, do: {key, opts[key]}
    Map.merge(%{_: :documentAttributeAudio, duration: round(opts[:duration] || 0)}, tags)
  end

  # An unknown extension gets the usual type for what's sent.
  defp mime_type(name, kind) do
    case {mime_type(name), kind} do
      {"application/octet-stream", :video} -> "video/mp4"
      {"application/octet-stream", :voice} -> "audio/ogg"
      {"application/octet-stream", :audio} -> "audio/mpeg"
      {known, _kind} -> known
    end
  end

  @doc """
  The MIME type of a file name, by its extension (`application/octet-stream` when unknown).

  ## Examples

      iex> Telixir.Client.MediaItem.mime_type("Living Room.JPG")
      "image/jpeg"
      iex> Telixir.Client.MediaItem.mime_type("contract")
      "application/octet-stream"

  """
  @spec mime_type(String.t()) :: String.t()
  def mime_type(name) do
    extension =
      name
      |> Path.extname()
      |> String.downcase()

    Map.get(@mime, extension, "application/octet-stream")
  end
end
