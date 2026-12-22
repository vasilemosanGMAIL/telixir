defmodule Telixir.Client.Download.Source do
  @moduledoc """
  What a download fetches, and from where (`Telixir.Client.Download`): the DC that stores the file,
  its TL `InputFileLocation`, its size when known, and the bytes themselves for a photo size
  stored inline (`photoCachedSize`, no request needed). `renew/3` builds it again from the
  message, fetched anew, when the file reference expired.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @typedoc "A planned download."
  @type t :: %{
          dc: pos_integer(),
          location: map(),
          size: non_neg_integer() | nil,
          type: String.t() | nil,
          inline: binary() | nil
        }

  @doc """
  The source of a `Telixir.Document`, or of a `Telixir.Photo` at size `type` (the largest when `nil`).
  """
  @spec of(Telixir.Photo.t() | Telixir.Document.t(), String.t() | nil) ::
          {:ok, t()} | {:error, Telixir.Error.t()}
  def of(%Telixir.Document{raw: %{dc_id: dc} = raw, size: size}, _type) do
    location = %{
      _: :inputDocumentFileLocation,
      id: raw.id,
      access_hash: raw.access_hash,
      file_reference: raw.file_reference,
      thumb_size: ""
    }

    {:ok, %{dc: dc, location: location, size: size, type: nil, inline: nil}}
  end

  def of(%Telixir.Photo{raw: %{dc_id: dc} = raw, sizes: sizes}, type) do
    with {:ok, size} <- photo_size(sizes, type) do
      location = %{
        _: :inputPhotoFileLocation,
        id: raw.id,
        access_hash: raw.access_hash,
        file_reference: raw.file_reference,
        thumb_size: size.type
      }

      inline = inline(raw.sizes, size.type)
      {:ok, %{dc: dc, location: location, size: size.size, type: size.type, inline: inline}}
    end
  end

  def of(_media, _type),
    do: {:error, Telixir.Error.new(:file_invalid, "the photo or document has no file location")}

  @doc """
  The source again, from `message` fetched anew for its fresh file reference (same size type):
  `messages.getMessages`, or `channels.getMessages` for a channel.
  """
  @spec renew(term(), Telixir.Message.t(), t(), timeout()) ::
          {:ok, t()} | {:error, Telixir.Error.t()}
  def renew(client, message, source, timeout) do
    with {:ok, request} <- messages_request(client, message, timeout),
         {:ok, %{messages: messages}} <- Requests.invoke(client, request, timeout: timeout),
         {:ok, media} <- media_of(messages, message.id),
         {:ok, renewed} <- of(media, source.type) do
      same_file(renewed, source)
    end
  end

  # An edited message can carry another file: the download is of the one it started with.
  defp same_file(%{location: %{id: id}} = renewed, %{location: %{id: id}}), do: {:ok, renewed}

  defp same_file(_renewed, _source),
    do: {:error, Telixir.Error.new(:file_invalid, "the message carries another file now")}

  defp photo_size([], _type),
    do: {:error, Telixir.Error.new(:file_invalid, "the photo has no sizes")}

  defp photo_size(sizes, nil), do: {:ok, List.last(sizes)}

  defp photo_size(sizes, type) do
    case Enum.find(sizes, &(&1.type == type)) do
      nil -> {:error, Telixir.Error.new(:file_invalid, "the photo has no size #{inspect(type)}")}
      size -> {:ok, size}
    end
  end

  defp inline(sizes, type) do
    Enum.find_value(sizes, fn
      %{_: :photoCachedSize, type: ^type, bytes: bytes} -> bytes
      _other -> nil
    end)
  end

  defp messages_request(client, message, timeout) do
    ids = [%{_: :inputMessageID, id: message.id}]

    case Telixir.Peer.split_id(message.chat_id) do
      {:channel, _id} ->
        # The message's chat carries the channel's access hash; its id alone needs the cache.
        with {:ok, {%{channel_id: id, access_hash: hash}, _chat_id}} <-
               Resolver.resolve(client, message.chat || message.chat_id, timeout) do
          channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
          {:ok, %{_: :"channels.getMessages", channel: channel, id: ids}}
        end

      _private_or_group ->
        {:ok, %{_: :"messages.getMessages", id: ids}}
    end
  end

  defp media_of(messages, id) do
    case Enum.find_value(messages, &media(&1, id)) do
      nil -> {:error, Telixir.Error.new(:file_invalid, "the message is gone, or has no file")}
      media -> {:ok, media}
    end
  end

  defp media(%{id: id, media: %{_: :messageMediaPhoto} = media}, id),
    do: Telixir.Photo.from_tl(media)

  defp media(%{id: id, media: %{_: :messageMediaDocument} = media}, id),
    do: Telixir.Document.from_tl(media)

  defp media(_message, _id), do: nil
end
