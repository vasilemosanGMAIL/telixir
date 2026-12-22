defmodule Telixir.Client.Subscribers do
  @moduledoc """
  Who receives each client's updates (`Telixir.subscribe/1`): a `Registry` with duplicate keys,
  keyed by client name, where each subscriber registers itself.

  Subscriptions belong to the subscribers, not to the updates engine: they exist before the
  client starts (so they get what it catches up on at start-up), survive engine and client
  restarts, and go away when the subscriber exits. Delivery reads the registry's ETS table
  from the engine, with no process hop.

  A `Telixir.Handler` subscribes as `:handler`: it doesn't get the messages an open conversation
  takes (`Telixir.Client.Conversations`), which raw subscribers still get. While no conversation
  is open, delivery is what it always was.
  """

  alias Telixir.Client.Conversations
  alias Telixir.Client.Updates.Entities

  @doc "The registry's child spec, started with the `:telixir` application."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @doc """
  Subscribes the caller to client `name`'s updates, as a raw subscriber (`nil`) or a
  `:handler`; subscribing twice delivers once.
  """
  @spec subscribe(term(), nil | :handler) :: :ok
  def subscribe(name, kind \\ nil) do
    if name in Registry.keys(__MODULE__, self()) do
      :ok
    else
      {:ok, _owner} = Registry.register(__MODULE__, name, kind)
      :ok
    end
  end

  @doc "Stops the caller's subscription to client `name`."
  @spec unsubscribe(term()) :: :ok
  def unsubscribe(name), do: Registry.unregister(__MODULE__, name)

  @doc """
  Sends each `{update, entities}` to every subscriber of client `name`, in order, as
  `{:telixir_update, name, update, entities}`, each update with only the users and chats it names
  (`Telixir.Client.Updates.Entities`).
  """
  @spec deliver(term(), [{map(), %{users: [map()], chats: [map()]}}]) :: :ok
  def deliver(_name, []), do: :ok

  # Trimmed only when someone takes them: a send-only account, with no subscriber, handler or
  # conversation, pays two lookups per batch instead of the trim (about 0.2 ms per 100).
  def deliver(name, deliveries) do
    cond do
      Conversations.open?(name) ->
        deliver_offered(name, Conversations.offer(name, Entities.trim(deliveries)))

      Registry.lookup(__MODULE__, name) != [] ->
        deliver_all(name, Entities.trim(deliveries))

      true ->
        :ok
    end
  end

  @doc """
  Sends `deliveries` to client `name`'s `Telixir.Handler`s only: the messages a conversation took
  and handed back unread (`Telixir.Client.Conversation.Server`). Raw subscribers had them already.
  """
  @spec deliver_to_handlers(term(), [{map(), map()}]) :: :ok
  def deliver_to_handlers(name, deliveries) do
    Registry.dispatch(__MODULE__, name, fn entries ->
      for {pid, :handler} <- entries,
          {update, entities} <- deliveries,
          do: send(pid, {:telixir_update, name, update, entities})
    end)
  end

  defp deliver_all(name, deliveries) do
    Registry.dispatch(__MODULE__, name, fn entries ->
      for {pid, _kind} <- entries,
          {update, entities} <- deliveries,
          do: send(pid, {:telixir_update, name, update, entities})
    end)
  end

  defp deliver_offered(name, offered) do
    Registry.dispatch(__MODULE__, name, fn entries ->
      for {pid, kind} <- entries,
          {update, entities, taken?} <- offered,
          not (taken? and kind == :handler),
          do: send(pid, {:telixir_update, name, update, entities})
    end)
  end
end
