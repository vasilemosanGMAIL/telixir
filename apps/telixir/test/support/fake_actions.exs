defmodule FakeTelegram.Actions do
  @moduledoc """
  Message actions for `FakeTelegram`: `messages.forwardMessages`,
  `messages.updatePinnedMessage`, `messages.sendReaction`, `messages.setTyping`,
  `messages.setBotCallbackAnswer`, `messages.readHistory` and `channels.readHistory` (`FakeTelegram.actions/2` lists them).

  Like Telegram:

    * a forward copies messages of the `:history` option (`FakeTelegram.History`), with the
      next pts (the account's, or the target channel's) as each new id, a `messageFwdHeader`
      naming the original sender (none with `drop_author`), and `updateMessageID` for each
      random id. Ids the source chat doesn't have are skipped; `MESSAGE_ID_INVALID` when
      none is left
    * pinning answers `updatePinnedMessages` (moving the account's pts), a reaction
      `updateMessageReactions` (no pts), reading `messages.affectedMessages` (pts + 1) for a
      private chat or group, `true` for a channel, and a chat action `true`
  """

  alias Telixir.TL.Defaults

  @doc "Answers an action request, given the fake's state agent."
  @spec handle(pid(), map()) :: term()
  def handle(state, request), do: answer(state, request)

  defp answer(state, %{_: :"messages.forwardMessages"} = request) do
    fake = Agent.get(state, & &1)
    chat_id = FakeTelegram.History.chat_id(fake, request.from_peer)
    messages = Map.get(fake.history, chat_id, [])
    source = Map.new(messages, &{&1.id, &1})

    if Enum.any?(request.id, &Map.has_key?(source, &1)),
      do: forwarded(state, request, source),
      else: {:error, 400, "MESSAGE_ID_INVALID"}
  end

  defp answer(state, %{_: :"messages.updatePinnedMessage", peer: peer, id: id} = request) do
    pts = FakeTelegram.next_pts(state)

    update = %{
      _: :updatePinnedMessages,
      pinned: not request.unpin,
      peer: peer(state, peer),
      messages: [id],
      pts: pts,
      pts_count: 1
    }

    container([update])
  end

  defp answer(state, %{_: :"messages.sendReaction", peer: peer, msg_id: id} = request) do
    results =
      for {reaction, order} <- Enum.with_index(Map.get(request, :reaction) || []),
          do: %{_: :reactionCount, reaction: reaction, count: 1, chosen_order: order}

    reactions = %{_: :messageReactions, results: results}

    container([
      %{_: :updateMessageReactions, peer: peer(state, peer), msg_id: id, reactions: reactions}
    ])
  end

  defp answer(_state, %{_: :"messages.setTyping"}), do: true
  defp answer(_state, %{_: :"messages.setBotCallbackAnswer"}), do: true

  defp answer(state, %{_: :"messages.readHistory"}) do
    %{_: :"messages.affectedMessages", pts: FakeTelegram.next_pts(state), pts_count: 1}
  end

  defp answer(_state, %{_: :"channels.readHistory"}), do: true

  defp forwarded(state, request, source) do
    to = peer(state, request.to_peer)

    request.id
    |> Enum.zip(request.random_id)
    |> Enum.filter(fn {id, _random_id} -> Map.has_key?(source, id) end)
    |> Enum.flat_map(fn {id, random_id} ->
      original = Map.fetch!(source, id)
      {kind, new_id} = next_id(state, to)

      message =
        Defaults.object(:message,
          id: new_id,
          peer_id: to,
          out: request.to_peer._ != :inputPeerSelf,
          message: original.message,
          fwd_from: header(original, request),
          silent: request.silent,
          date: 1_700_000_000
        )

      [
        %{_: :updateMessageID, id: new_id, random_id: random_id},
        %{_: kind, message: message, pts: new_id, pts_count: 1}
      ]
    end)
    |> container()
  end

  defp next_id(state, %{_: :peerChannel, channel_id: channel}) do
    pts =
      Agent.get_and_update(state, fn fake ->
        next = Map.get(fake.channel_pts, channel, 0) + 1
        {next, %{fake | channel_pts: Map.put(fake.channel_pts, channel, next)}}
      end)

    {:updateNewChannelMessage, pts}
  end

  defp next_id(state, _peer), do: {:updateNewMessage, FakeTelegram.next_pts(state)}

  defp header(_original, %{drop_author: true}), do: nil

  defp header(original, _request) do
    from = Map.get(original, :from_id) || original.peer_id
    Defaults.object(:messageFwdHeader, from_id: from, date: original.date)
  end

  defp container(updates),
    do: %{_: :updates, updates: updates, users: [], chats: [], date: 0, seq: 0}

  defp peer(_state, %{_: :inputPeerUser, user_id: id}), do: %{_: :peerUser, user_id: id}
  defp peer(_state, %{_: :inputPeerChat, chat_id: id}), do: %{_: :peerChat, chat_id: id}

  defp peer(_state, %{_: :inputPeerChannel, channel_id: id}),
    do: %{_: :peerChannel, channel_id: id}

  defp peer(state, %{_: :inputPeerSelf}),
    do: %{_: :peerUser, user_id: FakeTelegram.self_id(state)}
end
