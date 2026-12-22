defmodule Telixir.Client.Delete do
  @moduledoc """
  The function behind `Telixir.delete_messages/4`: deletes messages of one chat, in the caller's
  process, 100 ids per request (Telegram's limit).

  Private chats and basic groups share the account's message ids, so their messages go
  through `messages.deleteMessages`; a channel or supergroup has its own ids and
  `channels.deleteMessages`. Telegram's answer moves the updates engine on, as a deletion
  update rebuilt from the request (`Telixir.Client.Updates.Kind.with_request/2`), so handlers see
  it too and no extra fetch is needed.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000
  @per_request 100
  @options [:revoke, :timeout]

  @typedoc "What `Telixir.delete_messages/4` takes: message ids, or the messages themselves."
  @type ids :: [integer() | Telixir.Message.t()]

  @doc "See `Telixir.delete_messages/4`."
  @spec delete_messages(term(), Telixir.Peer.t(), ids(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Telixir.Error.t()}
  def delete_messages(client, peer, messages, opts \\ []) when is_list(messages) do
    opts = Keyword.validate!(opts, @options)
    deadline = Requests.deadline(opts[:timeout] || @default_timeout)
    ids = Enum.map(messages, &id!/1)

    case ids do
      [] -> {:ok, 0}
      ids -> resolve_and_delete(client, peer, ids, {opts, deadline})
    end
  end

  @doc "See `Telixir.delete_message/2`."
  @spec delete_message(Telixir.Message.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def delete_message(%Telixir.Message{client: client, id: id} = message, opts \\ []) do
    with {:ok, _count} <- delete_messages(client, message, [id], opts), do: :ok
  end

  defp resolve_and_delete(client, peer, ids, {opts, deadline}) do
    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)) do
      revoke? = Keyword.get(opts, :revoke, true)
      unique = Enum.uniq(ids)
      chunks = Enum.chunk_every(unique, @per_request)
      requests = Enum.map(chunks, &request(input, &1, revoke?))
      Enum.reduce_while(requests, {:ok, 0}, &delete_chunk(client, &1, &2, deadline))
    end
  end

  defp delete_chunk(client, request, {:ok, count}, deadline) do
    case Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      {:ok, %{pts_count: deleted}} -> {:cont, {:ok, count + deleted}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp request(%{_: :inputPeerChannel, channel_id: id, access_hash: hash}, ids, _revoke?) do
    channel = %{_: :inputChannel, channel_id: id, access_hash: hash}
    %{_: :"channels.deleteMessages", channel: channel, id: ids}
  end

  defp request(_user_or_chat, ids, true),
    do: %{_: :"messages.deleteMessages", revoke: true, id: ids}

  defp request(_user_or_chat, ids, false), do: %{_: :"messages.deleteMessages", id: ids}

  defp id!(id) when is_integer(id) and id > 0, do: id
  defp id!(%Telixir.Message{id: id}), do: id

  # The value isn't shown: it could be a message's content.
  defp id!(_other) do
    raise ArgumentError, "expected message ids (positive integers) or Telixir.Message structs"
  end
end
