defmodule FakeTelegram.Media do
  @moduledoc """
  The media side of `FakeTelegram`: file parts (`upload.saveFilePart`,
  `upload.saveBigFilePart`), `messages.uploadMedia`, `messages.sendMedia`,
  `messages.sendMultiMedia`, `messages.editMessage` and `messages.getBotCallbackAnswer`.

  Like Telegram, a file must have all its parts before it's used (`FILE_PARTS_INVALID`
  otherwise), and a stored photo or document is found again by its id. Sent messages take
  the next pts as their id, as `messages.sendMessage` does in the fake.
  """

  alias Telixir.TL.Defaults

  @doc "Answers a media request, given the fake's state agent."
  @spec handle(pid(), map()) :: term()
  def handle(state, %{_: name, file_id: id, file_part: part, bytes: bytes})
      when name in [:"upload.saveFilePart", :"upload.saveBigFilePart"] do
    Agent.update(state, &put_in(&1, [:uploads, Access.key(id, %{}), part], byte_size(bytes)))
    true
  end

  def handle(state, %{_: :"messages.uploadMedia", media: media}) do
    with {:ok, stored} <- message_media(state, media) do
      Agent.update(state, &put_in(&1, [:stored, stored_id(stored)], stored))
      stored
    end
  end

  def handle(state, %{_: :"messages.sendMedia"} = request) do
    with {:ok, media} <- message_media(state, request.media) do
      Agent.update(state, &put_in(&1, [:stored, stored_id(media)], media))
      entry = {request.random_id, request.message, Map.get(request, :entities), media}
      answer = updates(state, request.peer, [entry], nil)
      FakeTelegram.react(state, request.peer, {:media, request.message})
      answer
    end
  end

  def handle(state, %{_: :"messages.sendMultiMedia", peer: peer, multi_media: items}) do
    entries =
      Enum.map(items, fn item ->
        {:ok, media} = message_media(state, item.media)
        {item.random_id, item.message, Map.get(item, :entities), media}
      end)

    answer = updates(state, peer, entries, System.unique_integer([:positive]))
    FakeTelegram.react(state, peer, {:album, length(items)})
    answer
  end

  def handle(state, %{_: :"messages.editMessage", peer: peer, id: id} = request) do
    pts = FakeTelegram.next_pts(state)

    message =
      Defaults.object(:message,
        id: id,
        peer_id: peer(state, peer),
        out: true,
        message: Map.get(request, :message) || "",
        entities: Map.get(request, :entities),
        reply_markup: Map.get(request, :reply_markup),
        date: 1_700_000_000,
        edit_date: 1_700_000_100
      )

    container([%{_: :updateEditMessage, message: message, pts: pts, pts_count: 1}])
  end

  def handle(state, %{_: :"messages.getBotCallbackAnswer", data: data} = request) do
    answer = Agent.get(state, &Map.get(&1.callback_answers, data, %{}))
    FakeTelegram.react(state, request.peer, {:callback, data})
    Map.merge(%{_: :"messages.botCallbackAnswer", cache_time: 0}, answer)
  end

  # --- media ---------------------------------------------------------------------------------

  defp message_media(state, %{_: :inputMediaUploadedPhoto, file: file} = media) do
    with {:ok, size} <- uploaded(state, file) do
      photo =
        Defaults.object(:photo,
          id: System.unique_integer([:positive]),
          access_hash: 77,
          file_reference: "ref",
          date: 1_700_000_000,
          dc_id: 2,
          sizes: [%{_: :photoSize, type: "y", w: 1280, h: 960, size: size}]
        )

      {:ok, %{_: :messageMediaPhoto, photo: photo, spoiler: Map.get(media, :spoiler, false)}}
    end
  end

  defp message_media(state, %{_: :inputMediaUploadedDocument, file: file} = media) do
    with {:ok, size} <- uploaded(state, file) do
      document =
        Defaults.object(:document,
          id: System.unique_integer([:positive]),
          access_hash: 78,
          file_reference: "ref",
          date: 1_700_000_000,
          dc_id: 2,
          mime_type: media.mime_type,
          size: size,
          attributes: media.attributes
        )

      {:ok, %{_: :messageMediaDocument, document: document}}
    end
  end

  defp message_media(state, %{_: kind, id: %{id: id}})
       when kind in [:inputMediaPhoto, :inputMediaDocument] do
    case Agent.get(state, &Map.fetch(&1.stored, id)) do
      {:ok, stored} -> {:ok, stored}
      :error -> {:error, 400, "MEDIA_INVALID"}
    end
  end

  # Every part must be there, numbered from 0.
  defp uploaded(state, %{id: id, parts: parts}) do
    saved = Agent.get(state, &Map.get(&1.uploads, id, %{}))

    numbers =
      saved
      |> Map.keys()
      |> Enum.sort()

    sizes = Map.values(saved)

    if numbers == Enum.to_list(0..(parts - 1)//1),
      do: {:ok, Enum.sum(sizes)},
      else: {:error, 400, "FILE_PARTS_INVALID"}
  end

  defp stored_id(%{photo: %{id: id}}), do: id
  defp stored_id(%{document: %{id: id}}), do: id

  # --- answers -------------------------------------------------------------------------------

  defp updates(state, input, entries, grouped_id) do
    peer = peer(state, input)
    self? = input._ == :inputPeerSelf

    entries
    |> Enum.flat_map(fn {random_id, text, entities, media} ->
      id = FakeTelegram.next_pts(state)

      message =
        Defaults.object(:message,
          id: id,
          peer_id: peer,
          out: not self?,
          message: text,
          entities: entities,
          media: media,
          grouped_id: grouped_id,
          date: 1_700_000_000
        )

      [
        %{_: :updateMessageID, id: id, random_id: random_id},
        %{_: :updateNewMessage, message: message, pts: id, pts_count: 1}
      ]
    end)
    |> container()
  end

  defp container(updates),
    do: %{_: :updates, updates: updates, users: [], chats: [], date: 0, seq: 0}

  defp peer(_state, %{_: :inputPeerUser, user_id: id}), do: %{_: :peerUser, user_id: id}

  defp peer(state, %{_: :inputPeerSelf}),
    do: %{_: :peerUser, user_id: FakeTelegram.self_id(state)}

  defp peer(_state, %{_: :inputPeerChat, chat_id: id}), do: %{_: :peerChat, chat_id: id}
end
