defmodule Telixir.Photo do
  @moduledoc """
  A photo in a message (`Telixir.Message.media`).

    * `id` - Telegram's id of the photo
    * `sizes` - the stored sizes, smallest first: `%{type: "x", width: 800, height: 600,
      size: bytes}` (`size` is `nil` when Telegram didn't say)
    * `width`, `height` - of the largest size
    * `date` - when it was uploaded
    * `spoiler?` - hidden until tapped
    * `raw` - the TL `photo`, with what downloading it needs (`access_hash`,
      `file_reference`, `dc_id`); left out of `inspect/1`
  """

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:id]
  defstruct [:id, :width, :height, :date, sizes: [], spoiler?: false, raw: nil]

  @type size :: %{
          type: String.t(),
          width: non_neg_integer(),
          height: non_neg_integer(),
          size: non_neg_integer() | nil
        }

  @type t :: %__MODULE__{
          id: integer(),
          width: non_neg_integer() | nil,
          height: non_neg_integer() | nil,
          date: DateTime.t() | nil,
          sizes: [size()],
          spoiler?: boolean(),
          raw: map() | nil
        }

  @doc """
  The photo of a TL `messageMediaPhoto`, or `nil` when it has none (expired, say).

  ## Examples

      iex> photo = %{_: :photo, id: 5, date: 0, sizes: [
      ...>   %{_: :photoSize, type: "m", w: 320, h: 240, size: 9000},
      ...>   %{_: :photoSizeProgressive, type: "y", w: 1280, h: 960, sizes: [100, 70000]}]}
      iex> Telixir.Photo.from_tl(%{_: :messageMediaPhoto, photo: photo, spoiler: false})
      ...> |> Map.take([:id, :width, :height])
      %{id: 5, width: 1280, height: 960}

  """
  @spec from_tl(map()) :: t() | nil
  def from_tl(%{_: :messageMediaPhoto, photo: %{_: :photo} = photo} = media) do
    stored = Enum.flat_map(photo.sizes, &size/1)
    sizes = Enum.sort_by(stored, &(&1.width * &1.height))
    largest = List.last(sizes) || %{width: nil, height: nil}

    %__MODULE__{
      id: photo.id,
      width: largest.width,
      height: largest.height,
      date: DateTime.from_unix!(photo.date),
      sizes: sizes,
      spoiler?: Map.get(media, :spoiler) == true,
      raw: photo
    }
  end

  def from_tl(_empty), do: nil

  defp size(%{_: :photoSize, type: type, w: w, h: h, size: size}),
    do: [%{type: type, width: w, height: h, size: size}]

  defp size(%{_: :photoSizeProgressive, type: type, w: w, h: h, sizes: sizes}),
    do: [%{type: type, width: w, height: h, size: List.last(sizes)}]

  defp size(%{_: :photoCachedSize, type: type, w: w, h: h, bytes: bytes}),
    do: [%{type: type, width: w, height: h, size: byte_size(bytes)}]

  # Stripped and empty sizes are thumbnails' placeholders, not stored sizes.
  defp size(_other), do: []
end
