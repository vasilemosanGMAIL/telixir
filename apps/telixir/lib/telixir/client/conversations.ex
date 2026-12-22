defmodule Telixir.Client.Conversations do
  @moduledoc """
  The open conversations (`Telixir.conversation/4`): a `Registry` with unique keys
  `{client, chat_id}`, each held by a `Telixir.Client.Conversation.Server` under a
  `DynamicSupervisor`, and a second `Registry` with duplicate keys, the client alone, so
  `open?/1` finds a client's conversations without looking at other clients'. All three start
  with the `:telixir` application.

  The updates engine calls `offer/2` before delivering, but only when a conversation is open
  in its client (`open?/1`: one ETS lookup per batch, nothing per update). It sends
  each open chat its messages, edits and read receipts, and marks the incoming messages a
  conversation takes, so `Telixir.Handler`s skip them (unless the conversation was opened with
  `handlers: :also`).
  """

  @supervisor Telixir.Client.Conversations.Supervisor
  @clients Telixir.Client.Conversations.Clients
  @new_message [:updateNewMessage, :updateNewChannelMessage]
  @edit_message [:updateEditMessage, :updateEditChannelMessage]

  @doc "The registry and the supervisor, for the application's tree."
  @spec children() :: [{module(), keyword()}]
  def children do
    [
      {Registry, keys: :unique, name: __MODULE__},
      {Registry, keys: :duplicate, name: @clients},
      {DynamicSupervisor, strategy: :one_for_one, name: @supervisor}
    ]
  end

  @doc "The name of the supervisor that conversations start under."
  @spec supervisor() :: Telixir.Client.Conversations.Supervisor
  def supervisor, do: @supervisor

  @doc """
  Whether a conversation is open in client `name`: one lookup of the client's own entries,
  whatever is open in other clients. (A match on `{name, :_}` in the unique registry would
  scan every conversation on the node: 33 µs per batch with 1,000 open, against 0.2 µs.)
  """
  @spec open?(term()) :: boolean()
  def open?(name), do: Registry.lookup(@clients, name) != []

  @doc "Whether TL `message` is one this account sent (its `out` flag)."
  @spec own?(map()) :: boolean()
  def own?(message), do: Telixir.TL.flag?(message, :out)

  @doc """
  Registers the calling process as the conversation in `chat_id` of client `client`, unless one
  is open there already.
  """
  @spec register(term(), integer(), :skip | :also) :: :ok | :already_open
  def register(client, chat_id, handlers) do
    case Registry.register(__MODULE__, {client, chat_id}, handlers) do
      {:ok, _owner} ->
        {:ok, _owner_too} = Registry.register(@clients, client, chat_id)
        :ok

      {:error, {:already_registered, _pid}} ->
        :already_open
    end
  end

  @doc "Takes the calling process's conversation out of both registries: nothing more is offered."
  @spec unregister(term(), integer()) :: :ok
  def unregister(client, chat_id) do
    :ok = Registry.unregister(__MODULE__, {client, chat_id})
    Registry.unregister(@clients, client)
  end

  @doc """
  Sends the conversations open in client `name` what's theirs among `deliveries`. Returns
  each delivery with whether a conversation took it (handlers skip those).
  """
  @spec offer(term(), [{map(), map()}]) :: [{map(), map(), boolean()}]
  def offer(name, deliveries), do: Enum.map(deliveries, &offer_one(name, &1))

  defp offer_one(name, {update, entities}) do
    with {chat_id, kind, payload} <- event(update),
         [{pid, handlers}] <- Registry.lookup(__MODULE__, {name, chat_id}) do
      send(pid, {:telixir_conversation, kind, payload, entities})
      {update, entities, kind == :message and handlers == :skip and not own?(payload)}
    else
      _none -> {update, entities, false}
    end
  end

  defp event(%{_: name, message: %{_: :message, peer_id: peer} = message})
       when name in @new_message,
       do: {Telixir.Peer.from_tl(peer), :message, message}

  defp event(%{_: name, message: %{_: :message, peer_id: peer} = message})
       when name in @edit_message,
       do: {Telixir.Peer.from_tl(peer), :edit, message}

  defp event(%{_: :updateReadHistoryOutbox, peer: peer, max_id: max_id}),
    do: {Telixir.Peer.from_tl(peer), :read, max_id}

  defp event(%{_: :updateReadChannelOutbox, channel_id: id, max_id: max_id}),
    do: {Telixir.Peer.id(:channel, id), :read, max_id}

  defp event(_update), do: nil
end
