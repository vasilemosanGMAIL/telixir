defmodule Telixir.Document do
  @moduledoc """
  A file in a message (`Telixir.Message.media`): a document, or an image, video, voice note or
  sticker sent as one.

    * `id` - Telegram's id of the file
    * `file_name` - its name, when it has one
    * `mime_type`, `size` (bytes)
    * `width`, `height` - for images and videos, when Telegram says
    * `duration` - for videos, voice notes and audio, in seconds, when Telegram says
    * `date` - when it was uploaded
    * `spoiler?` - hidden until tapped
    * `raw` - the TL `document`, with what downloading it needs (`access_hash`,
      `file_reference`, `dc_id`); left out of `inspect/1`
  """

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:id]
  defstruct [
    :id,
    :file_name,
    :mime_type,
    :size,
    :width,
    :height,
    :duration,
    :date,
    spoiler?: false,
    raw: nil
  ]

  @type t :: %__MODULE__{
          id: integer(),
          file_name: String.t() | nil,
          mime_type: String.t() | nil,
          size: non_neg_integer() | nil,
          width: non_neg_integer() | nil,
          height: non_neg_integer() | nil,
          duration: number() | nil,
          date: DateTime.t() | nil,
          spoiler?: boolean(),
          raw: map() | nil
        }

  @doc """
  The document of a TL `messageMediaDocument`, or `nil` when it has none.

  ## Examples

      iex> document = %{_: :document, id: 9, date: 0, mime_type: "image/jpeg", size: 2048,
      ...>   attributes: [%{_: :documentAttributeFilename, file_name: "house.jpg"},
      ...>                %{_: :documentAttributeImageSize, w: 800, h: 600}]}
      iex> Telixir.Document.from_tl(%{_: :messageMediaDocument, document: document})
      ...> |> Map.take([:file_name, :mime_type, :size, :width])
      %{file_name: "house.jpg", mime_type: "image/jpeg", size: 2048, width: 800}

  """
  @spec from_tl(map()) :: t() | nil
  def from_tl(%{_: :messageMediaDocument, document: %{_: :document} = document} = media) do
    base = %__MODULE__{
      id: document.id,
      mime_type: document.mime_type,
      size: document.size,
      date: DateTime.from_unix!(document.date),
      spoiler?: Map.get(media, :spoiler) == true,
      raw: document
    }

    Enum.reduce(document.attributes || [], base, &attribute/2)
  end

  def from_tl(_empty), do: nil

  defp attribute(%{_: :documentAttributeFilename, file_name: name}, document),
    do: %{document | file_name: name}

  defp attribute(%{_: :documentAttributeVideo, w: w, h: h, duration: duration}, document),
    do: %{document | width: w, height: h, duration: duration}

  defp attribute(%{_: :documentAttributeImageSize, w: w, h: h}, document),
    do: %{document | width: w, height: h}

  defp attribute(%{_: :documentAttributeAudio, duration: duration}, document),
    do: %{document | duration: duration}

  defp attribute(_other, document), do: document
end
