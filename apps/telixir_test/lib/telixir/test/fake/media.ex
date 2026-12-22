defmodule Telixir.Test.Fake.Media do
  @moduledoc """
  The files side of `Telixir.Test.Fake.Telegram`: the parts the client uploads, and the TL
  `MessageMedia` a sent `InputMedia` becomes, as Telegram would store it. A photo or
  document the client sent can be sent again by its id (`inputMediaPhoto`,
  `inputMediaDocument`); its bytes aren't kept, so it can't be downloaded.
  """

  alias Telixir.Test.Fake.Objects

  @typedoc "Uploaded parts by file id, and stored media by photo or document id."
  @type t :: %{
          uploads: %{integer() => %{non_neg_integer() => non_neg_integer()}},
          stored: %{integer() => map()},
          next_id: pos_integer()
        }

  @doc "No uploads, no stored media; the first one stored gets id `first_id`."
  @spec new(pos_integer()) :: t()
  def new(first_id), do: %{uploads: %{}, stored: %{}, next_id: first_id}

  @doc "Keeps the size of part `part` of upload `file_id`."
  @spec save_part(t(), integer(), non_neg_integer(), binary()) :: t()
  def save_part(media, file_id, part, bytes) do
    parts = Map.get(media.uploads, file_id, %{})
    saved = Map.put(parts, part, byte_size(bytes))
    %{media | uploads: Map.put(media.uploads, file_id, saved)}
  end

  @doc """
  The TL `MessageMedia` that `input` (an `InputMedia`) becomes, stored for sending again; an
  RPC error as Telegram gives it when the upload is incomplete or the media unknown.
  """
  @spec message_media(t(), map()) :: {:ok, map(), t()} | {:error, integer(), String.t()}
  def message_media(media, %{_: :inputMediaUploadedPhoto, file: file}) do
    with {:ok, size} <- uploaded(media, file) do
      store(media, &Objects.photo(&1, size))
    end
  end

  def message_media(media, %{_: :inputMediaUploadedDocument, file: file} = input) do
    with {:ok, size} <- uploaded(media, file) do
      store(media, &Objects.document(&1, size, input.mime_type, input.attributes))
    end
  end

  def message_media(media, %{_: kind, id: %{id: id}})
      when kind in [:inputMediaPhoto, :inputMediaDocument] do
    case Map.fetch(media.stored, id) do
      {:ok, stored} -> {:ok, stored, media}
      :error -> {:error, 400, "MEDIA_INVALID"}
    end
  end

  def message_media(_media, %{_: _other}), do: {:error, 400, "MEDIA_INVALID"}

  defp store(media, build) do
    {stored, next} = put(media, build)
    {:ok, stored, next}
  end

  @doc """
  Stores the `MessageMedia` that `build` makes from a new photo or document id (a user's
  made-up photo, say), and returns it.
  """
  @spec put(t(), (pos_integer() -> map())) :: {map(), t()}
  def put(media, build) do
    id = media.next_id
    stored = build.(id)
    {stored, %{media | stored: Map.put(media.stored, id, stored), next_id: id + 1}}
  end

  @doc """
  The MIME type of a file name, for the types tests send; `application/octet-stream` for
  others.

      iex> Telixir.Test.Fake.Media.mime_type("plan.PDF")
      "application/pdf"
  """
  @spec mime_type(String.t()) :: String.t()
  def mime_type(file_name) do
    extension = Path.extname(file_name)

    case String.downcase(extension) do
      ".pdf" -> "application/pdf"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".png" -> "image/png"
      ".txt" -> "text/plain"
      ".zip" -> "application/zip"
      _other -> "application/octet-stream"
    end
  end

  # Every part must be there, numbered from 0, as Telegram checks.
  defp uploaded(media, %{id: id, parts: parts}) do
    saved = Map.get(media.uploads, id, %{})
    keys = Map.keys(saved)
    numbers = Enum.sort(keys)
    sizes = Map.values(saved)

    if numbers == Enum.to_list(0..(parts - 1)//1),
      do: {:ok, Enum.sum(sizes)},
      else: {:error, 400, "FILE_PARTS_INVALID"}
  end
end
