defmodule Telixir.Client.Dialogs.Page do
  @moduledoc """
  One page of `messages.getDialogs` (`Telixir.Client.Dialogs`): its `Telixir.Dialog`s, each with its chat
  and latest message, and where the next page starts.
  """

  @typedoc "Where a page of dialogs starts: `{offset_date, offset_id, offset_peer}`."
  @type offset :: {integer(), integer(), map()}

  @doc """
  The page's dialogs (folders left out), each chat once: none of `seen`, nor twice in the page.
  Returns them with `seen` grown by them.
  """
  @spec dialogs(map(), MapSet.t(integer()), term(), integer() | nil) ::
          {[Telixir.Dialog.t()], MapSet.t(integer())}
  def dialogs(%{dialogs: raw} = result, seen, client, self_id) do
    # Users and chats are built once, for the messages and the dialogs alike.
    entities = Telixir.Message.index_entities(%{users: result.users, chats: result.chats})
    messages = messages(result.messages, entities, client, self_id)
    chats = entities.telixir_index

    {given, now_seen} =
      Enum.reduce(raw, {[], seen}, fn
        %{_: :dialog, peer: peer} = dialog, {acc, known} ->
          chat_id = Telixir.Peer.from_tl(peer)

          if MapSet.member?(known, chat_id),
            do: {acc, known},
            else:
              {[Telixir.Dialog.from_tl(dialog, messages, chats) | acc],
               MapSet.put(known, chat_id)}

        _folder, acc_known ->
          acc_known
      end)

    {:lists.reverse(given), now_seen}
  end

  @doc """
  Where the page after this one starts: after its last dialog that has what an offset needs (its
  latest message, with a date, and an input peer), scanning back from the end. Folder entries
  don't count: the archive's sits on top of the main list, and its latest message is older than
  chats after it, which an offset from it would skip. `nil` when no dialog has it.
  """
  @spec next_offset(map()) :: offset() | nil
  def next_offset(%{dialogs: raw} = result) do
    raw
    |> :lists.reverse()
    |> Enum.find_value(fn
      %{_: :dialog, peer: peer, top_message: top} ->
        offset(result, peer, top)

      _other ->
        nil
    end)
  end

  defp offset(result, peer, top) do
    with %{date: date} <- Enum.find(result.messages, &top_message?(&1, peer, top)),
         %{} = input <- input_peer(peer, result) do
      {date, top, input}
    else
      _missing -> nil
    end
  end

  defp top_message?(%{id: id, peer_id: peer}, peer, id), do: true
  defp top_message?(_message, _peer, _id), do: false

  defp input_peer(%{_: :peerUser, user_id: id}, %{users: users}) do
    case Enum.find(users, &(&1.id == id)) do
      %{access_hash: hash} when is_integer(hash) ->
        %{_: :inputPeerUser, user_id: id, access_hash: hash}

      _other ->
        nil
    end
  end

  defp input_peer(%{_: :peerChat, chat_id: id}, _result), do: %{_: :inputPeerChat, chat_id: id}

  defp input_peer(%{_: :peerChannel, channel_id: id}, %{chats: chats}) do
    # A channel the account was banned from still has its access hash.
    case Enum.find(chats, &(&1.id == id and Map.get(&1, :_) in [:channel, :channelForbidden])) do
      %{access_hash: hash} when is_integer(hash) ->
        %{_: :inputPeerChannel, channel_id: id, access_hash: hash}

      _other ->
        nil
    end
  end

  defp messages(raw, entities, client, self_id) do
    for message <- raw,
        built = Telixir.Message.from_tl(message, entities, client, self_id),
        built != nil,
        into: %{},
        do: {{built.chat_id, built.id}, built}
  end
end
