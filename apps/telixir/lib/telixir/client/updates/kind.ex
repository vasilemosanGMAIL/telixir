defmodule Telixir.Client.Updates.Kind do
  @moduledoc """
  What an incoming `Updates` object is, and which sequence each `Update` in it belongs to
  ([spec](https://core.telegram.org/api/updates)). Pure, for `Telixir.Client.Updates`.

  The short forms `updateShortMessage` and `updateShortChatMessage` become the
  `updateNewMessage` they stand for, so subscribers see one shape for new messages.
  """

  @typedoc "The users and chats an update refers to."
  @type entities :: %{users: [map()], chats: [map()]}

  @typedoc "An `Updates` object, sorted."
  @type t ::
          {:too_long}
          | {:single, map(), entities()}
          | {:container, [map()], entities(), seq_start :: integer(), seq :: integer(),
             date :: integer()}
          | {:unknown, atom()}

  @no_entities %{users: [], chats: []}

  @doc """
  Sorts an `Updates` object. `self_id` (the logged-in user) fills in the sender of messages
  the account sent itself, which the short forms leave out.
  """
  @spec of_updates(map(), integer() | nil) :: t()
  def of_updates(%{_: :updatesTooLong}, _self_id), do: {:too_long}

  def of_updates(%{_: :updateShort, update: update}, _self_id),
    do: {:single, update, @no_entities}

  def of_updates(%{_: :updateShortMessage} = short, self_id) do
    from = if short.out, do: self_id, else: short.user_id
    peer = %{_: :peerUser, user_id: short.user_id}
    {:single, new_message(short, from, peer), @no_entities}
  end

  def of_updates(%{_: :updateShortChatMessage} = short, _self_id) do
    peer = %{_: :peerChat, chat_id: short.chat_id}
    {:single, new_message(short, short.from_id, peer), @no_entities}
  end

  # The answer to our own messages.sendMessage, with the message rebuilt from the request
  # (with_request/2): handlers see it as a new message, like the same send from another app.
  def of_updates(%{_: :updateShortSentMessage, message: %{} = message} = sent, self_id) do
    from = if is_integer(self_id), do: %{_: :peerUser, user_id: self_id}
    update = %{_: :updateNewMessage, message: %{message | from_id: from}}
    {:single, Map.merge(update, %{pts: sent.pts, pts_count: sent.pts_count}), @no_entities}
  end

  # Without the request: it carries pts but no message.
  def of_updates(%{_: :updateShortSentMessage} = sent, _self_id),
    do: {:single, sent, @no_entities}

  def of_updates(%{_: :updates} = updates, _self_id),
    do: {:container, updates.updates, entities(updates), updates.seq, updates.seq, updates.date}

  def of_updates(%{_: :updatesCombined} = updates, _self_id) do
    {:container, updates.updates, entities(updates), updates.seq_start, updates.seq, updates.date}
  end

  def of_updates(%{_: name}, _self_id), do: {:unknown, name}

  @doc """
  `result` with what the engine needs from the `request` that produced it: an
  `updateShortSentMessage` (Telegram's answer to `messages.sendMessage` in private chats and
  basic groups) carries only the new id and date, so the message is rebuilt from the
  request. A `messages.affectedMessages` (the answer to `messages.deleteMessages` and
  `channels.deleteMessages`) carries only pts, so it becomes the deletion update, with the
  request's ids. Anything else is returned as it is.

  ## Examples

      iex> sent = %{_: :updateShortSentMessage, id: 9, date: 5, pts: 3, pts_count: 1, entities: nil, media: nil}
      iex> request = %{_: :"messages.sendMessage", peer: %{_: :inputPeerUser, user_id: 7, access_hash: 1}, message: "hi"}
      iex> %{message: message} = Telixir.Client.Updates.Kind.with_request(sent, request)
      iex> {message.id, message.peer_id, message.message, message.flags}
      {9, %{_: :peerUser, user_id: 7}, "hi", [:out]}

      iex> affected = %{_: :"messages.affectedMessages", pts: 12, pts_count: 2}
      iex> request = %{_: :"messages.deleteMessages", revoke: true, id: [4, 5]}
      iex> Telixir.Client.Updates.Kind.with_request(affected, request).update
      %{_: :updateDeleteMessages, messages: [4, 5], pts: 12, pts_count: 2}

      iex> affected = %{_: :"messages.affectedMessages", pts: 13, pts_count: 1}
      iex> request = %{_: :"messages.readHistory", peer: %{_: :inputPeerSelf}, max_id: 0}
      iex> Telixir.Client.Updates.Kind.with_request(affected, request).update
      %{_: :pts_moved, pts: 13, pts_count: 1}

  """
  @spec with_request(map(), map()) :: map()
  def with_request(%{_: :updateShortSentMessage} = sent, %{_: :"messages.sendMessage"} = request) do
    case peer(request.peer) do
      nil -> sent
      peer -> Map.put(sent, :message, sent_message(sent, request, peer))
    end
  end

  # The answer to a deletion carries only pts: the update is rebuilt from the request's ids.
  def with_request(
        %{_: :"messages.affectedMessages"} = affected,
        %{_: :"messages.deleteMessages", id: ids}
      ) do
    update = %{_: :updateDeleteMessages, messages: ids}
    %{_: :updateShort, update: Map.merge(update, Map.take(affected, [:pts, :pts_count]))}
  end

  def with_request(
        %{_: :"messages.affectedMessages"} = affected,
        %{_: :"channels.deleteMessages", channel: %{channel_id: channel}, id: ids}
      ) do
    update = %{_: :updateDeleteChannelMessages, channel_id: channel, messages: ids}
    %{_: :updateShort, update: Map.merge(update, Map.take(affected, [:pts, :pts_count]))}
  end

  # Reading: the answer only moves the pts (as TDLib takes it). What was read, and what's still
  # unread, isn't in it: `:pts_moved` keeps the sequence and is never delivered.
  def with_request(
        %{_: :"messages.affectedMessages", pts: pts, pts_count: count},
        %{_: :"messages.readHistory"}
      ),
      do: %{_: :updateShort, update: %{_: :pts_moved, pts: pts, pts_count: count}}

  # Joining a chat wraps its updates (the new chat, pts) in a result of its own.
  def with_request(%{_: :"messages.chatInviteJoinResultOk", updates: updates}, _request),
    do: updates

  def with_request(result, _request), do: result

  defp peer(%{_: :inputPeerUser, user_id: id}), do: %{_: :peerUser, user_id: id}
  defp peer(%{_: :inputPeerChat, chat_id: id}), do: %{_: :peerChat, chat_id: id}
  defp peer(_other), do: nil

  defp sent_message(sent, request, peer) do
    reply_to =
      case request do
        %{reply_to: %{reply_to_msg_id: id}} -> %{_: :messageReplyHeader, reply_to_msg_id: id}
        _none -> nil
      end

    %{
      _: :message,
      id: sent.id,
      peer_id: peer,
      from_id: nil,
      flags: [:out],
      message: request.message,
      date: sent.date,
      entities: Map.get(sent, :entities) || Map.get(request, :entities),
      media: Map.get(sent, :media),
      reply_to: reply_to,
      reply_markup: Map.get(request, :reply_markup)
    }
  end

  @doc """
  The sequence an `Update` belongs to:

    * `{:pts, pts, pts_count}`: the common box,
    * `{:qts, qts}`: secret chats and bot events,
    * `{:channel, channel_id, pts, pts_count}`: that channel's own box,
    * `{:channel_too_long, channel_id, pts | nil}`: the channel has news to fetch with
      `updates.getChannelDifference`,
    * `:none`: not in a sequence (typing, statuses, channel views, ...): applies at once.

  ## Examples

      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateNewMessage, pts: 5, pts_count: 1, message: %{peer_id: %{_: :peerUser}}})
      {:pts, 5, 1}
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateNewChannelMessage, pts: 5, pts_count: 1, message: %{peer_id: %{_: :peerChannel, channel_id: 3}}})
      {:channel, 3, 5, 1}
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateDeleteChannelMessages, channel_id: 3, messages: [1], pts: 6, pts_count: 1})
      {:channel, 3, 6, 1}
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateNewChannelMessage, pts: 7, pts_count: 1, message: %{_: :messageEmpty, id: 1, peer_id: nil}})
      :none
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateChannelTooLong, channel_id: 3, pts: nil})
      {:channel_too_long, 3, nil}
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateReadChannelInbox, channel_id: 3, max_id: 9, pts: 6})
      :none
      iex> Telixir.Client.Updates.Kind.sequence(%{_: :updateUserTyping, user_id: 1})
      :none

  """
  @spec sequence(map()) ::
          {:pts, integer(), integer()}
          | {:qts, integer()}
          | {:channel, integer(), integer(), integer()}
          | {:channel_too_long, integer(), integer() | nil}
          | :none
  def sequence(%{qts: qts}) when is_integer(qts), do: {:qts, qts}

  def sequence(%{_: :updateChannelTooLong, channel_id: channel} = update),
    do: {:channel_too_long, channel, update.pts}

  def sequence(%{channel_id: channel, pts: pts, pts_count: count})
      when is_integer(channel) and is_integer(pts) and is_integer(count),
      do: {:channel, channel, pts, count}

  # Channel updates that carry the whole message name the channel in its peer.
  def sequence(%{
        message: %{peer_id: %{_: :peerChannel, channel_id: channel}},
        pts: pts,
        pts_count: count
      })
      when is_integer(pts) and is_integer(count),
      do: {:channel, channel, pts, count}

  # A channel message update without a channel peer (`messageEmpty`) can't be placed in its
  # channel; it must not move the common pts either.
  def sequence(%{_: name}) when name in [:updateNewChannelMessage, :updateEditChannelMessage],
    do: :none

  # Updates about a channel without a step in its sequence (views, reads, typing, ...).
  def sequence(%{channel_id: channel}) when is_integer(channel), do: :none

  def sequence(%{pts: pts, pts_count: count}) when is_integer(pts) and is_integer(count),
    do: {:pts, pts, count}

  def sequence(_update), do: :none

  defp entities(%{users: users, chats: chats}), do: %{users: users, chats: chats}

  defp new_message(short, from, peer) do
    message = %{
      _: :message,
      id: short.id,
      flags: short_flags(short),
      from_id: from && %{_: :peerUser, user_id: from},
      peer_id: peer,
      message: short.message,
      date: short.date,
      fwd_from: short.fwd_from,
      via_bot_id: short.via_bot_id,
      reply_to: short.reply_to,
      entities: short.entities,
      ttl_period: short.ttl_period
    }

    %{_: :updateNewMessage, message: message, pts: short.pts, pts_count: short.pts_count}
  end

  # A `message` keeps its flags as a list (Telixir.TL.Schema.Codegen.grouped?/1), in schema order;
  # the short update has them as keys.
  defp short_flags(short) do
    for name <- [:out, :mentioned, :media_unread, :silent], Map.get(short, name) == true, do: name
  end
end
