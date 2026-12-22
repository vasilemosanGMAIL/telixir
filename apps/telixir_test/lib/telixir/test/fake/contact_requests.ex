defmodule Telixir.Test.Fake.ContactRequests do
  @moduledoc """
  The fake's answers for a user account's contacts and searches: `contacts.getContacts`,
  `contacts.importContacts`, `contacts.deleteContacts`, `contacts.block` and
  `contacts.unblock`, `contacts.search` and `messages.searchGlobal`.

  Like Telegram, it refuses them all to a bot (`BOT_METHOD_INVALID`): start the fake with
  `me: [bot?: false]`. A fake user's phone is `+99966` and their id (`Telixir.Test.Fake.user/2`),
  so importing that number finds them. The account's contacts and the users it blocked are
  kept in its state (`contacts`, `blocked`). A search of chats looks at the names and
  usernames of the users the fake knows and the titles of its groups, contacts first. A
  search of messages looks at every message the fake holds, newest first, in one page.
  """

  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects

  @doc "Answers one of the requests above."
  # It works on the fake's state without calling Telixir.Test.Fake.Telegram, which calls it.
  @spec handle(map(), map()) :: {term(), map()}
  def handle(_request, %{me: %{bot?: true}} = state),
    do: {{:error, 400, "BOT_METHOD_INVALID"}, state}

  def handle(%{_: :"contacts.getContacts"}, state) do
    ids = for {id, true} <- Enum.sort(state.contacts), do: id
    contacts = for id <- ids, do: %{_: :contact, user_id: id, mutual: false}
    users = Members.users(state, ids)
    {%{_: :"contacts.contacts", contacts: contacts, saved_count: 0, users: users}, state}
  end

  def handle(%{_: :"contacts.importContacts", contacts: contacts}, state) do
    found = for contact <- contacts, id = by_phone(state, contact.phone), do: {contact, id}
    imported = for {contact, id} <- found, do: imported(contact, id)
    ids = for {_contact, id} <- found, do: id
    added = %{state | contacts: Map.merge(state.contacts, Map.from_keys(ids, true))}

    {%{
       _: :"contacts.importedContacts",
       imported: imported,
       popular_invites: [],
       retry_contacts: [],
       users: Members.users(added, ids)
     }, added}
  end

  def handle(%{_: :"contacts.deleteContacts", id: users}, state) do
    ids = for %{user_id: id} <- users, do: id
    kept = %{state | contacts: Map.drop(state.contacts, ids)}
    {Objects.updates([], Members.users(kept, ids), []), kept}
  end

  def handle(%{_: method, id: peer}, state)
      when method in [:"contacts.block", :"contacts.unblock"] do
    case peer do
      %{_: :inputPeerUser, user_id: id} -> {true, blocked(state, id, method)}
      _other -> {{:error, 400, "PEER_ID_INVALID"}, state}
    end
  end

  def handle(%{_: :"contacts.search", q: query, limit: limit}, state) do
    users = matching_users(state, query)
    {mine, others} = Enum.split_with(users, &Map.has_key?(state.contacts, &1))
    chats = matching_chats(state, query)
    results = Enum.take(others ++ chats, max(limit - length(mine), 0))
    {found(state, mine, results), state}
  end

  def handle(%{_: :"messages.searchGlobal", q: query, limit: limit}, state) do
    needle = String.downcase(query)
    matching = for {_id, message} <- state.messages, contains?(message, needle), do: message
    newest = Enum.sort_by(matching, & &1.id, :desc)
    {page(state, Enum.take(newest, limit)), state}
  end

  defp contains?(message, needle) do
    text = String.downcase(message[:message] || "")
    String.contains?(text, needle)
  end

  defp page(state, messages) do
    chat_ids = for message <- messages, uniq: true, do: Objects.chat_id(message.peer_id)
    senders = for %{from_id: %{user_id: id}} <- messages, do: id
    people = for id <- chat_ids, id > 0, do: id
    chats = for id <- chat_ids, id < 0, do: Members.chat(state, id)
    Objects.messages(messages, Members.users(state, senders ++ people), chats)
  end

  defp found(state, mine, results) do
    people = for id <- results, id > 0, do: id

    %{
      _: :"contacts.found",
      my_results: Enum.map(mine, &%{_: :peerUser, user_id: &1}),
      results: Enum.map(results, &peer/1),
      users: Members.users(state, mine ++ people),
      chats: for(chat_id <- results, chat_id < 0, do: Members.chat(state, chat_id))
    }
  end

  defp by_phone(state, phone) do
    digits = String.replace(phone, ~r/\D/, "")

    Enum.find_value(state.users, fn {id, _user} ->
      if digits == "99966#{id}" and id != state.me.id, do: id
    end)
  end

  defp imported(contact, id),
    do: %{_: :importedContact, user_id: id, client_id: contact.client_id}

  defp blocked(state, id, :"contacts.block"),
    do: %{state | blocked: Map.put(state.blocked, id, true)}

  defp blocked(state, id, :"contacts.unblock"),
    do: %{state | blocked: Map.delete(state.blocked, id)}

  defp matching_users(state, query) do
    needle = String.downcase(query)

    for {id, user} <- Enum.sort(state.users),
        id != state.me.id,
        name = String.downcase("#{user.first_name} #{user[:last_name]} #{user.username}"),
        String.contains?(name, needle),
        do: id
  end

  defp matching_chats(state, query) do
    needle = String.downcase(query)
    groups = for {id, group} <- state.groups, do: {-id, group.title}

    channels =
      for {id, channel} <- state.channels.channels, do: {Channels.chat_id(id), channel.title}

    named = Enum.sort(groups ++ channels)
    for {chat_id, title} <- named, named?(title, needle), do: chat_id
  end

  defp named?(title, needle) do
    lower = String.downcase(title)
    String.contains?(lower, needle)
  end

  defp peer(id) when id > 0, do: %{_: :peerUser, user_id: id}
  defp peer(chat_id), do: Objects.peer(chat_id)
end
