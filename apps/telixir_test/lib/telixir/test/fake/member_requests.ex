defmodule Telixir.Test.Fake.MemberRequests do
  @moduledoc """
  The fake's answers to member requests, on the records `Telixir.Test.Fake.Members` keeps. A change
  answers as Telegram does, with `updates`, and queues the member update it makes in the
  state's `push`, which the server sends after the answer.
  """

  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects

  @date 1_700_000_000

  @doc "Answers a member request (see the moduledoc)."
  @spec handle(map(), map()) :: {term(), map()}
  def handle(%{_: :"channels.getParticipants"} = request, state) do
    with {:ok, chat_id} <- channel(state, request.channel) do
      matching =
        for entry <- listed(state, chat_id), wanted?(state, entry, request.filter), do: entry

      page = Enum.slice(matching, request.offset, request.limit)
      {page(state, chat_id, page, length(matching)), state}
    end
  end

  def handle(%{_: :"channels.getParticipant"} = request, state) do
    with {:ok, chat_id} <- channel(state, request.channel),
         {:ok, user_id} <- user(state, request.participant) do
      case Members.get(state, chat_id, user_id) do
        nil ->
          {{:error, 400, "USER_NOT_PARTICIPANT"}, state}

        record ->
          participant = Members.participant(chat_id, user_id, record)
          users = Members.users(state, [user_id])

          {%{
             _: :"channels.channelParticipant",
             participant: participant,
             chats: [],
             users: users
           }, state}
      end
    end
  end

  def handle(%{_: :"messages.getFullChat", chat_id: id}, state) do
    with {:ok, chat_id} <- group(state, id) do
      entries = listed(state, chat_id)

      participants =
        for {user_id, record} <- entries, do: Members.participant(chat_id, user_id, record)

      full = %{
        _: :chatFull,
        id: id,
        about: "",
        participants: chat_participants(id, participants),
        notify_settings: %{_: :peerNotifySettings}
      }

      users = Members.users(state, for({user_id, _record} <- entries, do: user_id))
      chats = [Members.chat(state, chat_id)]
      {%{_: :"messages.chatFull", full_chat: full, chats: chats, users: users}, state}
    end
  end

  def handle(%{_: :"channels.editBanned"} = request, state) do
    with {:ok, chat_id} <- channel(state, request.channel),
         {:ok, user_id} <- user(state, request.participant) do
      rights = request.banned_rights
      old = Members.get(state, chat_id, user_id)
      new = banned(old, {set(rights), rights.until_date}, state.me.id)
      changed(state, {chat_id, user_id}, new)
    end
  end

  def handle(%{_: :"channels.editAdmin"} = request, state) do
    with {:ok, chat_id} <- channel(state, request.channel),
         {:ok, user_id} <- user(state, request.user_id) do
      old = Members.get(state, chat_id, user_id)
      rank = if request.rank in [nil, ""], do: nil, else: request.rank
      new = promoted(old, {set(request.admin_rights), rank}, state.me.id)
      changed(state, {chat_id, user_id}, new)
    end
  end

  def handle(%{_: :"messages.deleteChatUser", chat_id: id} = request, state) do
    with {:ok, chat_id} <- group(state, id),
         {:ok, user_id} <- user(state, request.user_id) do
      case Members.get(state, chat_id, user_id) do
        nil -> {{:error, 400, "USER_NOT_PARTICIPANT"}, state}
        _record -> changed(state, {chat_id, user_id}, nil)
      end
    end
  end

  def handle(%{_: :"messages.editChatAdmin", chat_id: id} = request, state) do
    with {:ok, chat_id} <- group(state, id),
         {:ok, user_id} <- user(state, request.user_id) do
      new =
        if request.is_admin,
          do: Members.record(:admin, state.me.id, rights: Telixir.Member.admin_rights()),
          else: Members.record(:member, state.me.id, [])

      {_updates, next} = changed(state, {chat_id, user_id}, new)
      {true, next}
    end
  end

  def handle(%{_: :"channels.leaveChannel"} = request, state) do
    with {:ok, chat_id} <- channel(state, request.channel),
         do: changed(state, {chat_id, state.me.id}, nil)
  end

  def handle(%{_: :"messages.exportChatInvite"} = request, state) do
    with {:ok, _chat_id} <- peer(state, request.peer) do
      count = state.invites + 1

      invite = %{
        _: :chatInviteExported,
        link: "https://t.me/+fake#{count}",
        admin_id: state.me.id,
        date: @date,
        expire_date: request.expire_date,
        usage_limit: request.usage_limit,
        title: request.title
      }

      needed = if request.request_needed, do: %{request_needed: true}, else: %{}
      {Map.merge(invite, needed), %{state | invites: count}}
    end
  end

  defp page(state, chat_id, page, count) do
    %{
      _: :"channels.channelParticipants",
      count: count,
      participants: for({id, record} <- page, do: Members.participant(chat_id, id, record)),
      chats: [],
      users: Members.users(state, for({id, _record} <- page, do: id))
    }
  end

  defp chat_participants(id, participants),
    do: %{_: :chatParticipants, chat_id: id, participants: participants, version: 1}

  # Telegram answers a change with the chat, and pushes the member update apart.
  defp changed(state, _place, {:error, code, text}), do: {{:error, code, text}, state}

  defp changed(state, {chat_id, _user_id} = place, new) do
    {updates, next} = Members.change(state, place, new, state.me.id)
    pushed = if updates, do: %{next | push: [updates | next.push]}, else: next
    {Objects.updates([], [], [Members.chat(state, chat_id)]), pushed}
  end

  # A ban (view_messages) removes; no restriction lifts one; others restrict.
  defp banned(%{status: :creator}, _rights, _by), do: {:error, 400, "USER_ADMIN_INVALID"}

  defp banned(old, {restrictions, until}, by) do
    cond do
      :view_messages in restrictions ->
        Members.record(:banned, by, restrictions: restrictions, until: until)

      restrictions != [] ->
        Members.record(:restricted, by, restrictions: restrictions, until: until)

      true ->
        lifted(old)
    end
  end

  defp lifted(%{status: :banned}), do: nil
  defp lifted(%{status: :restricted} = old), do: Members.record(:member, old.by, date: old.date)
  defp lifted(old), do: old

  defp promoted(%{status: :creator}, _rights, _by), do: {:error, 400, "USER_CREATOR"}

  defp promoted(%{status: :admin} = old, {[], _rank}, _by),
    do: Members.record(:member, old.by, date: old.date)

  defp promoted(old, {[], _rank}, _by), do: old

  defp promoted(_old, {rights, rank}, by),
    do: Members.record(:admin, by, rights: rights, rank: rank)

  defp set(rights), do: for({name, true} <- rights, do: name)

  defp listed(state, chat_id) do
    members = Map.get(state.members, chat_id, %{})
    Enum.sort_by(members, fn {id, record} -> {record.date, id} end)
  end

  defp wanted?(_state, {_id, record}, %{_: :channelParticipantsRecent}),
    do: record.status != :banned

  defp wanted?(state, {id, record}, %{_: :channelParticipantsSearch, q: q}),
    do: record.status != :banned and named?(state, id, q)

  defp wanted?(_state, {_id, record}, %{_: :channelParticipantsAdmins}),
    do: record.status in [:creator, :admin]

  defp wanted?(state, {id, _record}, %{_: :channelParticipantsBots}),
    do: match?(%{bot?: true}, Map.get(state.users, id))

  defp wanted?(state, {id, record}, %{_: :channelParticipantsKicked, q: q}),
    do: record.status == :banned and named?(state, id, q)

  defp wanted?(state, {id, record}, %{_: :channelParticipantsBanned, q: q}),
    do: record.status == :restricted and named?(state, id, q)

  defp wanted?(_state, _entry, _filter), do: false

  defp named?(_state, _id, ""), do: true

  defp named?(state, id, q) do
    user = Map.get(state.users, id, %{first_name: "", username: nil})
    names = Enum.reject([user.first_name, user.username], &is_nil/1)

    text =
      names
      |> Enum.join(" ")
      |> String.downcase()

    String.contains?(text, String.downcase(q))
  end

  defp channel(state, %{_: :inputChannel, channel_id: id}) do
    if Channels.known?(state, id),
      do: {:ok, Channels.chat_id(id)},
      else: {{:error, 400, "CHANNEL_INVALID"}, state}
  end

  defp channel(state, _other), do: {{:error, 400, "CHANNEL_INVALID"}, state}

  defp group(state, id) do
    if Map.has_key?(state.groups, id),
      do: {:ok, -id},
      else: {{:error, 400, "CHAT_ID_INVALID"}, state}
  end

  defp peer(state, %{_: :inputPeerChat, chat_id: id}), do: group(state, id)

  defp peer(state, %{_: :inputPeerChannel} = input),
    do: channel(state, %{input | _: :inputChannel})

  defp peer(state, _other), do: {{:error, 400, "PEER_ID_INVALID"}, state}

  defp user(state, %{_: kind}) when kind in [:inputPeerSelf, :inputUserSelf],
    do: {:ok, state.me.id}

  defp user(state, %{_: kind, user_id: id}) when kind in [:inputPeerUser, :inputUser] do
    if Map.has_key?(state.users, id),
      do: {:ok, id},
      else: {{:error, 400, "USER_ID_INVALID"}, state}
  end

  defp user(state, _other), do: {{:error, 400, "USER_ID_INVALID"}, state}
end
