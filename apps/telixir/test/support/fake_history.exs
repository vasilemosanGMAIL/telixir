defmodule FakeTelegram.History do
  @moduledoc """
  Chat history for `FakeTelegram`: `messages.getHistory`, `messages.search`,
  `messages.getDialogs`, `messages.getMessages` and `channels.getMessages`.

  Options of `FakeTelegram.start/1` it reads:

    * `:history` - chat id (Bot API style) => its TL messages (any order). Message ids are the
      account's own for private chats and basic groups, and per channel for channels, as on
      Telegram
    * `:page_cap` - the most messages a history page gives, whatever the `limit` (Telegram can
      give fewer than asked mid-history)
    * `:pinned` - chat ids pinned in the chat list, in order
    * `:archived` - chat ids in the archive (folder 1)
    * `:missing_tops` - chat ids whose latest message a dialogs page leaves out
    * `:stored_messages` - id => a TL message `messages.getMessages` also finds

  Like Telegram:

    * history comes newest first, from below `offset_id`, within `min_id` and `max_id`; a
      private chat or group answers `messages.messages` (complete) once nothing older is
      left, a slice otherwise; a channel always answers `messages.channelMessages`
    * dialogs come most recent first (by their latest message's date, then id), from below
      `offset_date`/`offset_id`; pinned ones first on the first page, and not again; none with
      `exclude_pinned`; `folder_id` 0 is the main list, with the archive as a `dialogFolder`
      entry on top of its first page, 1 the archive, left out both
    * `messages.getMessages` looks across every private chat and group, as the account's ids
      are shared there
  """

  alias Telixir.TL.Defaults

  @channel_offset 1_000_000_000_000

  @doc "Answers a history request, given the fake's state agent."
  @spec handle(pid(), map()) :: term()
  def handle(state, %{_: :"messages.getHistory", peer: peer} = request) do
    fake = Agent.get(state, & &1)
    chat_id = chat_id(fake, peer)
    messages = Map.get(fake.history, chat_id, [])
    page(fake, chat_id, messages, request)
  end

  def handle(state, %{_: :"messages.search", peer: peer, q: query} = request) do
    fake = Agent.get(state, & &1)
    chat_id = chat_id(fake, peer)
    all = Map.get(fake.history, chat_id, [])
    matching = for %{message: text} = message <- all, text =~ query, do: message
    page(fake, chat_id, matching, request)
  end

  def handle(state, %{_: :"messages.getDialogs"} = request) do
    fake = Agent.get(state, & &1)
    dialogs(fake, request)
  end

  def handle(state, %{_: :"messages.getMessages", id: ids}) do
    fake = Agent.get(state, & &1)

    shared =
      for {chat_id, messages} <- fake.history,
          chat_id > -@channel_offset,
          message <- messages,
          do: message

    by_id(fake, ids, shared, :"messages.messages", nil)
  end

  def handle(state, %{_: :"channels.getMessages", channel: channel, id: ids}) do
    fake = Agent.get(state, & &1)
    chat_id = -(@channel_offset + channel.channel_id)
    by_id(fake, ids, Map.get(fake.history, chat_id, []), :"messages.channelMessages", chat_id)
  end

  # --- history -------------------------------------------------------------------------------

  defp page(fake, chat_id, messages, request) do
    older = older(messages, request)
    given = Enum.take(older, min(request.limit, fake.page_cap || request.limit))
    {users, chats} = entities(fake, [chat_id])
    fields = [messages: given, users: users, chats: chats, count: length(older)]
    kind = kind(chat_id, length(given) == length(older))
    Defaults.object(kind, fields)
  end

  defp older(messages, request) do
    sorted = Enum.sort_by(messages, & &1.id, :desc)

    Enum.filter(sorted, fn %{id: id} ->
      (request.offset_id == 0 or id < request.offset_id) and id > request.min_id and
        (request.max_id == 0 or id < request.max_id)
    end)
  end

  defp kind(chat_id, _all?) when chat_id < -@channel_offset, do: :"messages.channelMessages"
  defp kind(_chat_id, true), do: :"messages.messages"
  defp kind(_chat_id, false), do: :"messages.messagesSlice"

  defp by_id(fake, ids, messages, kind, chat_id) do
    stored = Map.values(fake.stored_messages)

    found =
      for %{id: id} <- ids do
        Enum.find(messages ++ stored, %{_: :messageEmpty, id: id}, &(&1.id == id))
      end

    chat_ids = if chat_id, do: [chat_id], else: Map.keys(fake.history)
    {users, chats} = entities(fake, chat_ids)
    Defaults.object(kind, messages: found, users: users, chats: chats)
  end

  # --- dialogs -------------------------------------------------------------------------------

  defp dialogs(fake, request) do
    tops = tops(fake)
    entries = entries(fake, tops, request)
    page = Enum.take(entries, request.limit)
    more? = length(entries) > request.limit
    chat_ids = for {_kind, chat_id, _top} <- page, do: chat_id
    {users, chats} = entities(fake, chat_ids)

    fields = [
      dialogs: Enum.map(page, &dialog(&1, fake)),
      messages: for({_kind, chat_id, top} <- page, chat_id not in fake.missing_tops, do: top),
      users: users,
      chats: chats
    ]

    if more?,
      do: Defaults.object(:"messages.dialogsSlice", [count: length(tops)] ++ fields),
      else: Defaults.object(:"messages.dialogs", fields)
  end

  defp entries(fake, tops, request) do
    first_page? = request.offset_id == 0 and request.offset_date == 0
    folder_entry(fake, tops, request, first_page?) ++ listed(fake, tops, request, first_page?)
  end

  # Each chat with its latest message, most recent first.
  defp tops(fake) do
    tops =
      for {chat_id, [_one | _more] = messages} <- fake.history,
          do: {chat_id, Enum.max_by(messages, & &1.id)}

    Enum.sort_by(tops, fn {_chat_id, top} -> {top.date, top.id} end, :desc)
  end

  # On the main list's first page: the archive, as one entry, before everything.
  defp folder_entry(fake, tops, %{folder_id: 0}, true) do
    case Enum.find(tops, fn {chat_id, _top} -> chat_id in fake.archived end) do
      {chat_id, top} -> [{:folder, chat_id, top}]
      nil -> []
    end
  end

  defp folder_entry(_fake, _tops, _request, _first_page?), do: []

  defp listed(fake, tops, request, first_page?) do
    in_folder = Enum.filter(tops, fn {chat_id, _top} -> in_folder?(fake, chat_id, request) end)
    pinned = if first_page?, do: pinned(fake, in_folder), else: []
    # Pinned chats come once: first on the first page, never with exclude_pinned.
    skip_pinned? = first_page? or Map.get(request, :exclude_pinned) == true

    rest =
      for {chat_id, top} <- in_folder,
          not (skip_pinned? and chat_id in fake.pinned),
          before_offset?(top, request),
          do: {:dialog, chat_id, top}

    pinned ++ rest
  end

  defp pinned(fake, tops) do
    for id <- fake.pinned, {_chat_id, top} <- [List.keyfind(tops, id, 0)], do: {:dialog, id, top}
  end

  defp in_folder?(fake, chat_id, %{folder_id: 0}), do: chat_id not in fake.archived
  defp in_folder?(fake, chat_id, %{folder_id: 1}), do: chat_id in fake.archived
  defp in_folder?(_fake, _chat_id, _all), do: true

  defp before_offset?(_top, %{offset_id: 0, offset_date: 0}), do: true

  defp before_offset?(top, request),
    do: {top.date, top.id} < {request.offset_date, request.offset_id}

  defp dialog({:folder, _chat_id, top}, _fake) do
    Defaults.object(:dialogFolder,
      folder: Defaults.object(:folder, id: 1, title: "Archived Chats"),
      peer: top.peer_id,
      top_message: top.id,
      unread_muted_peers_count: 0,
      unread_unmuted_peers_count: 0,
      unread_muted_messages_count: 0,
      unread_unmuted_messages_count: 0
    )
  end

  defp dialog({:dialog, chat_id, top}, fake) do
    Defaults.object(:dialog,
      peer: top.peer_id,
      top_message: top.id,
      unread_count: 0,
      unread_mentions_count: 0,
      pinned: chat_id in fake.pinned,
      folder_id: if(chat_id in fake.archived, do: 1)
    )
  end

  # --- peers ---------------------------------------------------------------------------------

  @doc "The Bot API style id of the chat an `InputPeer` names, given the fake's state."
  @spec chat_id(map(), map()) :: integer()
  def chat_id(fake, %{_: :inputPeerSelf}), do: Map.fetch!(fake.accounts, fake.signed_in).id
  def chat_id(_fake, %{_: :inputPeerUser, user_id: id}), do: id
  def chat_id(_fake, %{_: :inputPeerChat, chat_id: id}), do: -id
  def chat_id(_fake, %{_: :inputPeerChannel, channel_id: id}), do: -(@channel_offset + id)

  # The directory's users and chats for these chat ids, as Telegram sends them along.
  defp entities(fake, chat_ids) do
    users = for %{_: :user, id: id} = user <- fake.directory, id in chat_ids, do: user

    chats =
      for %{_: kind, id: id} = chat <- fake.directory,
          kind in [:chat, :channel],
          bot_api_id(kind, id) in chat_ids,
          do: chat

    {users, chats}
  end

  defp bot_api_id(:chat, id), do: -id
  defp bot_api_id(:channel, id), do: -(@channel_offset + id)
end
