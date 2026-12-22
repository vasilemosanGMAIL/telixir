defmodule Telixir.Test.Fake.ProfileRequests do
  @moduledoc """
  The fake's answers about profiles: `users.getFullUser` and `channels.getFullChannel` (for
  `Telixir.get_chat_info/3`), `account.updateProfile` and `account.updateUsername`.

  A user's bio is `about` in their fake user (`""` unless the account set its own). The
  account's own full user, for a bot, carries its default command menu
  (`Telixir.Test.Fake.Commands`). A supergroup's member counts come from its members.
  """

  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects

  @doc "Answers one of the requests above."
  # It works on the fake's state without calling Telixir.Test.Fake.Telegram, which calls it.
  @spec handle(map(), map()) :: {term(), map()}
  def handle(%{_: :"users.getFullUser", id: input}, state) do
    with {:ok, user} <- user(state, input) do
      full = %{
        _: :userFull,
        id: user.id,
        about: Map.get(user, :about, ""),
        settings: %{_: :peerSettings},
        notify_settings: %{_: :peerNotifySettings},
        common_chats_count: 0,
        bot_info: bot_info(state, user)
      }

      tl = tl_user(state, user)
      {%{_: :"users.userFull", full_user: full, chats: [], users: [tl]}, state}
    end
  end

  def handle(%{_: :"channels.getFullChannel", channel: %{channel_id: id}}, state) do
    if Channels.known?(state, id),
      do: {channel_full(state, id), state},
      else: {{:error, 400, "CHANNEL_INVALID"}, state}
  end

  def handle(%{_: :"account.updateProfile"} = request, state) do
    changes =
      for key <- [:first_name, :last_name, :about], request[key], do: field(key, request[key])

    if Keyword.get(changes, :first_name) == "",
      do: {{:error, 400, "FIRSTNAME_INVALID"}, state},
      else: changed(state, Map.new(changes))
  end

  def handle(%{_: :"account.updateUsername", username: name}, state) do
    owner = Map.get(state.usernames, String.downcase(name))

    cond do
      owner not in [nil, state.me.id] -> {{:error, 400, "USERNAME_OCCUPIED"}, state}
      name == (state.me.username || "") -> {{:error, 400, "USERNAME_NOT_MODIFIED"}, state}
      true -> changed(%{state | usernames: unnamed(state)}, %{username: blank(name)})
    end
  end

  # A cleared last name is no last name, as Telegram returns it.
  defp field(:last_name, name), do: {:last_name, blank(name)}
  defp field(key, value), do: {key, value}

  defp channel_full(state, id) do
    chat_id = Channels.chat_id(id)
    members = Map.get(state.members, chat_id, %{})
    records = Map.values(members)

    full = %{
      _: :channelFull,
      id: id,
      about: "",
      participants_count: Enum.count(records, &(&1.status != :banned)),
      admins_count: Enum.count(records, &(&1.status in [:creator, :admin])),
      read_inbox_max_id: 0,
      read_outbox_max_id: 0,
      unread_count: 0,
      chat_photo: %{_: :photoEmpty, id: 0},
      notify_settings: %{_: :peerNotifySettings},
      bot_info: [],
      pts: pts(state, chat_id)
    }

    %{_: :"messages.chatFull", full_chat: full, chats: [Members.chat(state, chat_id)], users: []}
  end

  defp pts(state, chat_id) do
    {channel, _state} = Channels.supergroup(state, chat_id)
    channel.pts
  end

  defp bot_info(state, %{id: id, bot?: true}) when id == state.me.id do
    commands = Map.get(state.commands, {:default, ""}, [])
    %{_: :botInfo, user_id: id, description: "", commands: commands}
  end

  defp bot_info(_state, %{bot?: true, id: id}), do: %{_: :botInfo, user_id: id, commands: []}
  defp bot_info(_state, _user), do: nil

  # The account's username is free again once it changes.
  defp unnamed(%{me: %{username: nil}} = state), do: state.usernames
  defp unnamed(state), do: Map.delete(state.usernames, String.downcase(state.me.username))

  defp blank(""), do: nil
  defp blank(name), do: name

  defp changed(state, changes) do
    me = Map.merge(state.me, changes)
    names = if me.username, do: Map.put(state.usernames, String.downcase(me.username), me.id)

    updated = %{
      state
      | me: me,
        users: Map.put(state.users, me.id, me),
        usernames: names || state.usernames
    }

    {tl_user(updated, me), updated}
  end

  defp tl_user(state, user) do
    flagged = Map.put(user, :self?, user.id == state.me.id)
    Objects.user(flagged)
  end

  defp user(state, %{_: :inputUserSelf}), do: {:ok, state.me}

  defp user(state, %{_: :inputUser, user_id: id}) do
    case Map.fetch(state.users, id) do
      {:ok, user} -> {:ok, user}
      :error -> {{:error, 400, "USER_ID_INVALID"}, state}
    end
  end

  defp user(state, _other), do: {{:error, 400, "USER_ID_INVALID"}, state}
end
