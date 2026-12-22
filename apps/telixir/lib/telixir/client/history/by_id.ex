defmodule Telixir.Client.History.ById do
  @moduledoc """
  Messages of a chat by id (`Telixir.get_messages/4`), 100 per request, in the caller's process:
  `channels.getMessages` for a channel, `messages.getMessages` otherwise.

  Private chats and basic groups share the account's message ids, so `messages.getMessages`
  answers for any of them: a message of another chat with that id isn't returned for this one.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @chunk 100
  # Message ids are 32-bit: a bigger one would be sent truncated.
  @max_id 2_147_483_647

  @doc "See `Telixir.get_messages/4`."
  @spec get_messages(term(), Telixir.Peer.t(), [pos_integer()], keyword()) ::
          {:ok, [Telixir.Message.t() | nil]} | {:error, Telixir.Error.t()}
  def get_messages(client, peer, ids, opts) do
    opts = Keyword.validate!(opts, timeout: 30_000)
    :ok = check_ids!(ids)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, resolved} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         {:ok, found} <- fetch(client, resolved, ids, deadline) do
      {:ok, Enum.map(ids, &Map.get(found, &1))}
    end
  end

  defp check_ids!(ids) do
    if is_list(ids) and Enum.all?(ids, &(is_integer(&1) and &1 in 1..@max_id)),
      do: :ok,
      else: raise(ArgumentError, "expected a list of message ids (positive 32-bit integers)")
  end

  defp fetch(client, {input, chat_id}, ids, deadline) do
    self_id = Client.self_id(client)
    unique = Enum.uniq(ids)
    chunks = Enum.chunk_every(unique, @chunk)

    Enum.reduce_while(chunks, {:ok, %{}}, fn chunk, {:ok, found} ->
      request = request(input, chunk)

      case Requests.invoke(client, request, timeout: Requests.left(deadline)) do
        {:ok, result} ->
          {:cont, {:ok, Map.merge(found, of_chat(result, chat_id, client, self_id))}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp request(%{_: :inputPeerChannel, channel_id: id, access_hash: hash}, ids) do
    channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
    %{_: :"channels.getMessages", channel: channel, id: message_ids(ids)}
  end

  defp request(_private_or_group, ids), do: %{_: :"messages.getMessages", id: message_ids(ids)}

  defp message_ids(ids), do: for(id <- ids, do: %{_: :inputMessageID, id: id})

  defp of_chat(%{messages: raw} = result, chat_id, client, self_id) do
    entities = Telixir.Message.index_entities(%{users: result.users, chats: result.chats})

    for message <- raw,
        built = Telixir.Message.from_tl(message, entities, client, self_id),
        match?(%Telixir.Message{chat_id: ^chat_id}, built),
        into: %{},
        do: {built.id, built}
  end
end
