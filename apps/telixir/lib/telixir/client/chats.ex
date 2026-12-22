defmodule Telixir.Client.Chats do
  @moduledoc """
  The function behind `Telixir.get_chat/3`: resolves a peer (`Telixir.Client.Resolver`), fetches it
  fresh from Telegram, and stores what comes back in the peer cache. Runs in the caller's
  process.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @doc "See `Telixir.get_chat/3`."
  @spec get_chat(term(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.User.t() | Telixir.Chat.t()} | {:error, Telixir.Error.t()}
  def get_chat(client, peer, opts \\ []) do
    opts = Keyword.validate!(opts, [:timeout])
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    deadline = Requests.deadline(timeout)

    with {:ok, {input, id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         request = fetch(input),
         {:ok, result} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      found(client, result, id)
    end
  end

  defp fetch(%{_: :inputPeerSelf}), do: %{_: :"users.getUsers", id: [%{_: :inputUserSelf}]}

  defp fetch(%{_: :inputPeerUser, user_id: id, access_hash: hash}),
    do: %{_: :"users.getUsers", id: [%{_: :inputUser, user_id: id, access_hash: hash}]}

  defp fetch(%{_: :inputPeerChat, chat_id: id}), do: %{_: :"messages.getChats", id: [id]}

  defp fetch(%{_: :inputPeerChannel, channel_id: id, access_hash: hash}) do
    channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
    %{_: :"channels.getChannels", id: [channel]}
  end

  defp found(client, [%{_: :user} = user], _id) do
    _user = Requests.remember(client, %{users: [user], chats: []})
    {:ok, Telixir.User.from_tl(user)}
  end

  defp found(client, %{chats: chats}, id) do
    _chats = Requests.remember(client, %{users: [], chats: chats})
    matching = Enum.find(chats, &match?(%Telixir.Chat{id: ^id}, Telixir.Chat.from_tl(&1)))
    if matching, do: {:ok, Telixir.Chat.from_tl(matching)}, else: missing(id)
  end

  defp found(_client, _other, id), do: missing(id)

  defp missing(id),
    do: {:error, Telixir.Error.new(:protocol, "Telegram didn't return peer #{id}")}
end
