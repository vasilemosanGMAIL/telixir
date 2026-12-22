defmodule Telixir.Client.Membership do
  @moduledoc """
  The account's own place in groups and channels, in the caller's process: joining
  (`Telixir.join_chat/3`, by a public chat or an invite link) and leaving (`Telixir.leave_chat/3`).
  """

  alias Telixir.Client.Members.Target
  alias Telixir.Client.Requests

  @default_timeout 30_000

  # https://t.me/+HASH, t.me/joinchat/HASH (the old form), tg://join?invite=HASH
  @invite ~r{^(?:(?:https?://)?(?:www\.)?(?:t|telegram)\.me/(?:\+|joinchat/)|tg://join\?invite=)([\w-]+)/?$}

  @doc "See `Telixir.join_chat/3`."
  @spec join(term(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Chat.t()} | {:error, Telixir.Error.t()}
  def join(client, target, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, request} <- join_request(client, target, deadline),
         {:ok, result} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      joined(client, result)
    end
  end

  defp join_request(client, target, deadline) do
    case invite_hash(target) do
      {:ok, hash} -> {:ok, %{_: :"messages.importChatInvite", hash: hash}}
      :error -> join_public(client, target, deadline)
    end
  end

  defp invite_hash(target) when is_binary(target) do
    case Regex.run(@invite, String.trim(target)) do
      [_link, hash] -> {:ok, hash}
      nil -> :error
    end
  end

  defp invite_hash(_target), do: :error

  defp join_public(client, target, deadline) do
    case Target.chat(client, target, deadline) do
      {:ok, {:channel, input, _id}} ->
        {:ok, %{_: :"channels.joinChannel", channel: input}}

      {:ok, {:chat, _chat_id, id}} ->
        {:error,
         Telixir.Error.new(:peer_invalid, "a basic group (#{id}) is joined by an invite link")}

      {:error, _error} = error ->
        error
    end
  end

  defp joined(client, %{_: :"messages.chatInviteJoinResultOk", updates: updates}) do
    _stored = Requests.remember(client, updates)

    case Map.get(updates, :chats, []) do
      [chat | _rest] -> {:ok, Telixir.Chat.from_tl(chat)}
      [] -> {:error, Telixir.Error.new(:protocol, "Telegram didn't return the chat joined")}
    end
  end

  # A chat whose bot verifies people first, in a web app only Telegram's own apps open.
  defp joined(_client, %{_: :"messages.chatInviteJoinResultWebView"}),
    do: {:error, Telixir.Error.new(:rpc_error, "joining this chat needs its bot's web app")}

  @doc "See `Telixir.leave_chat/3`."
  @spec leave(term(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def leave(client, peer, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, chat} <- Target.chat(client, peer, deadline),
         {:ok, _result} <-
           Requests.invoke(client, leave_request(chat), timeout: Requests.left(deadline)) do
      :ok
    end
  end

  defp leave_request({:channel, input, _id}), do: %{_: :"channels.leaveChannel", channel: input}

  defp leave_request({:chat, chat_id, _id}),
    do: %{_: :"messages.deleteChatUser", chat_id: chat_id, user_id: %{_: :inputUserSelf}}
end
