defmodule Telixir.Client.ChatSearch do
  @moduledoc """
  Users, groups and channels found by name (`Telixir.search_chats/3`, `contacts.search`): the
  account's own chats and contacts first, then public ones. Runs in the caller's process.
  """

  alias Telixir.Client.Requests

  @doc "See `Telixir.search_chats/3`."
  @spec search_chats(term(), String.t(), keyword()) ::
          {:ok, [Telixir.User.t() | Telixir.Chat.t()]} | {:error, Telixir.Error.t()}
  def search_chats(client, query, opts \\ []) when is_binary(query) do
    opts = Keyword.validate!(opts, limit: 20, timeout: 30_000)
    limit = opts[:limit]

    unless is_integer(limit) and limit in 1..100,
      do: raise(ArgumentError, "limit: expected 1 to 100, got: #{inspect(limit)}")

    request = %{_: :"contacts.search", q: query, limit: limit}

    case Requests.invoke(client, request, timeout: opts[:timeout]) do
      {:ok, %{_: :"contacts.found"} = found} ->
        _found = Requests.remember(client, found)
        {:ok, peers(found)}

      {:ok, _other} ->
        {:error, Telixir.Error.new(:protocol, "contacts.search: no results in the answer")}

      {:error, _error} = error ->
        error
    end
  end

  # Your own chats and contacts first (my_results), then the rest, each once.
  defp peers(%{my_results: mine, results: others, users: users, chats: chats}) do
    people = Map.new(users, &{{:peerUser, &1.id}, Telixir.User.from_tl(&1)})
    known = Enum.reduce(chats, people, &put_chat/2)

    (mine ++ others)
    |> Enum.map(&Map.get(known, key(&1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp put_chat(%{_: kind} = chat, known) when kind in [:channel, :channelForbidden],
    do: Map.put(known, {:peerChannel, chat.id}, Telixir.Chat.from_tl(chat))

  defp put_chat(%{_: kind} = chat, known) when kind in [:chat, :chatForbidden],
    do: Map.put(known, {:peerChat, chat.id}, Telixir.Chat.from_tl(chat))

  defp put_chat(_empty, known), do: known

  defp key(%{_: :peerUser, user_id: id}), do: {:peerUser, id}
  defp key(%{_: :peerChat, chat_id: id}), do: {:peerChat, id}
  defp key(%{_: :peerChannel, channel_id: id}), do: {:peerChannel, id}
end
