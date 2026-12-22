defmodule Telixir.Test.Fake.Commands do
  @moduledoc """
  The bot's command menus in `Telixir.Test.Fake`, by scope and language: `bots.setBotCommands`,
  `bots.getBotCommands` and `bots.resetBotCommands`. Like Telegram, they're for bots only
  (`USER_BOT_REQUIRED`), and a menu is read back for exactly its scope and language.

  A scope is kept as `Telixir.set_commands/3` names it, with chat ids Bot API style: `:default`,
  `:private_chats`, `:group_chats`, `:group_admins`, `{:chat, id}`, `{:chat_admins, id}` or
  `{:chat_member, chat_id, user_id}`.
  """

  alias Telixir.Test.Fake.Channels

  @doc "Answers `bots.setBotCommands`, `bots.getBotCommands` or `bots.resetBotCommands`."
  @spec handle(map(), map()) :: {term(), map()}
  def handle(_request, %{me: %{bot?: false}} = state),
    do: {{:error, 400, "USER_BOT_REQUIRED"}, state}

  def handle(%{_: name, scope: scope, lang_code: lang} = request, state) do
    case key(state, scope) do
      {:ok, key} -> menu(name, request, {key, lang}, state)
      :error -> {{:error, 400, "PEER_ID_INVALID"}, state}
    end
  end

  defp menu(:"bots.setBotCommands", %{commands: commands}, key, state),
    do: {true, %{state | commands: Map.put(state.commands, key, commands)}}

  defp menu(:"bots.getBotCommands", _request, key, state),
    do: {Map.get(state.commands, key, []), state}

  defp menu(:"bots.resetBotCommands", _request, key, state),
    do: {true, %{state | commands: Map.delete(state.commands, key)}}

  @doc "The menu of `scope` (as the moduledoc keeps it) and `lang`, as `{command, description}`."
  @spec menu(map(), term(), String.t()) :: [{String.t(), String.t()}]
  def menu(state, scope, lang) do
    commands = Map.get(state.commands, {scope, lang}, [])
    for %{command: command, description: text} <- commands, do: {command, text}
  end

  defp key(_state, %{_: :botCommandScopeDefault}), do: {:ok, :default}
  defp key(_state, %{_: :botCommandScopeUsers}), do: {:ok, :private_chats}
  defp key(_state, %{_: :botCommandScopeChats}), do: {:ok, :group_chats}
  defp key(_state, %{_: :botCommandScopeChatAdmins}), do: {:ok, :group_admins}

  defp key(state, %{_: :botCommandScopePeer, peer: peer}),
    do: with({:ok, id} <- chat_id(state, peer), do: {:ok, {:chat, id}})

  defp key(state, %{_: :botCommandScopePeerAdmins, peer: peer}),
    do: with({:ok, id} <- chat_id(state, peer), do: {:ok, {:chat_admins, id}})

  defp key(state, %{_: :botCommandScopePeerUser, peer: peer, user_id: user}) do
    with {:ok, id} <- chat_id(state, peer),
         {:ok, user_id} <- user_id(state, user),
         do: {:ok, {:chat_member, id, user_id}}
  end

  defp key(_state, _scope), do: :error

  defp chat_id(state, %{_: :inputPeerSelf}), do: {:ok, state.me.id}
  defp chat_id(state, %{_: :inputPeerUser, user_id: id}), do: known(state.users, id, id)
  defp chat_id(state, %{_: :inputPeerChat, chat_id: id}), do: known(state.groups, id, -id)

  defp chat_id(state, %{_: :inputPeerChannel, channel_id: id}) do
    if Channels.known?(state, id), do: {:ok, Channels.chat_id(id)}, else: :error
  end

  defp chat_id(_state, _peer), do: :error

  defp user_id(state, %{_: :inputUserSelf}), do: {:ok, state.me.id}
  defp user_id(state, %{_: :inputUser, user_id: id}), do: known(state.users, id, id)
  defp user_id(_state, _user), do: :error

  defp known(map, key, id), do: if(Map.has_key?(map, key), do: {:ok, id}, else: :error)
end
