defmodule FakeTelegram.Members do
  @moduledoc """
  Members for `FakeTelegram`: the `:members` option maps `{:channel, id}` to TL
  `ChannelParticipant`s and `{:chat, id}` to TL `ChatParticipant`s, with their users in
  `:directory`. `:invites` maps an invite hash to the channel id it joins.

  Like Telegram:

    * `channels.getParticipants` filters (recent and search leave the kicked out; admins, bots,
      kicked, banned) and
      pages by `offset` and `limit`, with the filter's whole `count`; `channels.getParticipant`
      answers `USER_NOT_PARTICIPANT` for someone not listed; `messages.getFullChat` gives a
      basic group's list
    * bans, promotions and removals answer an empty `updates` (`messages.editChatAdmin`,
      `true`), joining `chatInviteJoinResultOk` with the chat, an unknown invite hash
      `INVITE_HASH_INVALID`, and `messages.exportChatInvite` a `chatInviteExported` with the
      request's fields

  `FakeTelegram.actions/2` lists the requests; nothing they ask changes the lists.
  """

  alias Telixir.TL.Defaults

  @doc "Answers a member request, given the fake's state agent."
  @spec handle(pid(), map()) :: term()
  def handle(state, request), do: answer(Agent.get(state, & &1), request)

  defp answer(fake, %{_: :"channels.getParticipants", channel: channel} = request) do
    all = Map.get(fake.members, {:channel, channel.channel_id}, [])
    matching = Enum.filter(all, &listed?(&1, request.filter, fake))

    page =
      matching
      |> Enum.drop(request.offset)
      |> Enum.take(request.limit)

    %{
      _: :"channels.channelParticipants",
      count: length(matching),
      participants: page,
      chats: [],
      users: users(fake, page)
    }
  end

  defp answer(fake, %{_: :"channels.getParticipant", channel: channel, participant: peer}) do
    all = Map.get(fake.members, {:channel, channel.channel_id}, [])

    case Enum.find(all, &(user_id(&1) == peer_user(fake, peer))) do
      nil ->
        {:error, 400, "USER_NOT_PARTICIPANT"}

      participant ->
        %{
          _: :"channels.channelParticipant",
          participant: participant,
          chats: [],
          users: users(fake, [participant])
        }
    end
  end

  defp answer(fake, %{_: :"messages.getFullChat", chat_id: id}) do
    participants = Map.get(fake.members, {:chat, id}, [])

    full =
      Defaults.object(:chatFull,
        id: id,
        about: "",
        participants: chat_participants(id, participants),
        notify_settings: %{_: :peerNotifySettings}
      )

    chats = for %{_: :chat, id: ^id} = chat <- fake.directory, do: chat
    %{_: :"messages.chatFull", full_chat: full, chats: chats, users: users(fake, participants)}
  end

  defp answer(_fake, %{_: :"messages.editChatAdmin"}), do: true

  defp answer(fake, %{_: :"channels.joinChannel", channel: channel}),
    do: joined(fake, channel.channel_id)

  defp answer(fake, %{_: :"messages.importChatInvite", hash: hash}) do
    case Map.fetch(fake.invites, hash) do
      {:ok, channel_id} -> joined(fake, channel_id)
      :error -> {:error, 400, "INVITE_HASH_INVALID"}
    end
  end

  defp answer(_fake, %{_: :"messages.exportChatInvite"} = request) do
    fields = Map.take(request, [:expire_date, :usage_limit, :request_needed, :title])

    %{_: :chatInviteExported, link: "https://t.me/+fake#{System.unique_integer([:positive])}"}
    |> Map.merge(%{admin_id: 42, date: 1_700_000_000})
    |> Map.merge(
      for {key, value} <- fields, value not in [nil, false], into: %{}, do: {key, value}
    )
  end

  defp answer(_fake, %{_: _bans_and_leaving}), do: empty([])

  defp chat_participants(id, participants),
    do: %{_: :chatParticipants, chat_id: id, participants: participants, version: 1}

  defp joined(fake, channel_id) do
    chats = for %{_: :channel, id: ^channel_id} = channel <- fake.directory, do: channel
    %{_: :"messages.chatInviteJoinResultOk", updates: empty(chats)}
  end

  defp empty(chats), do: %{_: :updates, updates: [], users: [], chats: chats, date: 0, seq: 0}

  defp listed?(participant, %{_: :channelParticipantsRecent}, _fake),
    do: not banned?(participant, true)

  defp listed?(participant, %{_: :channelParticipantsAdmins}, _fake),
    do: participant._ in [:channelParticipantCreator, :channelParticipantAdmin]

  defp listed?(participant, %{_: :channelParticipantsBots}, fake) do
    user = participant_user(fake, participant)
    Telixir.TL.flag?(user, :bot)
  end

  defp listed?(participant, %{_: :channelParticipantsKicked, q: q}, fake),
    do: banned?(participant, true) and named?(fake, participant, q)

  defp listed?(participant, %{_: :channelParticipantsBanned, q: q}, fake),
    do: banned?(participant, false) and named?(fake, participant, q)

  defp listed?(participant, %{_: :channelParticipantsSearch, q: q}, fake),
    do: not banned?(participant, true) and named?(fake, participant, q)

  defp banned?(%{_: :channelParticipantBanned, banned_rights: rights}, kicked?),
    do: Map.get(rights, :view_messages) == true == kicked?

  defp banned?(_participant, _kicked?), do: false

  defp named?(_fake, _participant, ""), do: true

  defp named?(fake, participant, q) do
    user = participant_user(fake, participant)
    names = Enum.reject([user.first_name, Map.get(user, :username)], &is_nil/1)
    Enum.any?(names, &String.contains?(String.downcase(&1), String.downcase(q)))
  end

  defp user_id(%{user_id: id}), do: id
  defp user_id(%{peer: %{user_id: id}}), do: id

  defp peer_user(_fake, %{_: :inputPeerUser, user_id: id}), do: id
  defp peer_user(_fake, %{_: :inputPeerSelf}), do: 42

  defp participant_user(fake, participant), do: user(fake, user_id(participant))

  defp user(fake, id), do: Enum.find(fake.directory, &(&1._ == :user and &1.id == id))

  defp users(fake, participants) do
    for participant <- participants,
        user = participant_user(fake, participant),
        user != nil,
        uniq: true,
        do: user
  end
end
