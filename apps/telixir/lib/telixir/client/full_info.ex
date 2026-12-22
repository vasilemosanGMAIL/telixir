defmodule Telixir.Client.FullInfo do
  @moduledoc """
  The function behind `Telixir.get_chat_info/3`: resolves the peer, asks Telegram for its full
  object (`users.getFullUser`, `channels.getFullChannel`, `messages.getFullChat`) and builds
  a `Telixir.ChatInfo`. Runs in the caller's process.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @doc "See `Telixir.get_chat_info/3`."
  @spec chat_info(term(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.ChatInfo.t()} | {:error, Telixir.Error.t()}
  def chat_info(client, peer, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, {input, id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         request = full(input),
         {:ok, result} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      info(Requests.remember(client, result), id)
    end
  end

  defp full(%{_: :inputPeerSelf}), do: %{_: :"users.getFullUser", id: %{_: :inputUserSelf}}

  defp full(%{_: :inputPeerUser, user_id: id, access_hash: hash}),
    do: %{_: :"users.getFullUser", id: %{_: :inputUser, user_id: id, access_hash: hash}}

  defp full(%{_: :inputPeerChat, chat_id: id}), do: %{_: :"messages.getFullChat", chat_id: id}

  defp full(%{_: :inputPeerChannel, channel_id: id, access_hash: hash}) do
    channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
    %{_: :"channels.getFullChannel", channel: channel}
  end

  # A user's own id is in the full object: `id` may be a self alias's.
  defp info(%{full_user: %{id: user_id} = full, users: users}, _id) do
    case Enum.find(users, &match?(%{_: :user, id: ^user_id}, &1)) do
      nil -> missing(user_id)
      user -> {:ok, Telixir.ChatInfo.from_tl(full, Telixir.User.from_tl(user))}
    end
  end

  defp info(%{full_chat: full, chats: chats}, id) do
    case Enum.find_value(chats, &chat_with(&1, id)) do
      nil -> missing(id)
      chat -> {:ok, Telixir.ChatInfo.from_tl(full, chat)}
    end
  end

  defp info(_other, id), do: missing(id)

  defp chat_with(raw, id) do
    case Telixir.Chat.from_tl(raw) do
      %Telixir.Chat{id: ^id} = chat -> chat
      _other -> nil
    end
  end

  defp missing(id),
    do: {:error, Telixir.Error.new(:protocol, "Telegram didn't return peer #{id}")}
end
