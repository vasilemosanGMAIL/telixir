defmodule Telixir.Client.Conversation.Runner do
  @moduledoc """
  The functions behind `Telixir.conversation/4`, `Telixir.Conversation.open/3` and `close/1`: they
  check the options, resolve the peer and start the conversation's
  `Telixir.Client.Conversation.Server`; `run/4` runs the caller's function with it and stops it
  afterwards, whatever the function does.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Conversation.Options
  alias Telixir.Client.Conversation.Server
  alias Telixir.Client.Conversations
  alias Telixir.Client.Resolver

  # Named by atom, not alias: Telixir.Conversation delegates open/close here, and this module
  # mustn't depend on it back (no cycles between files).
  @conversation :"Elixir.Telixir.Conversation"

  @doc "See `Telixir.conversation/4`."
  @spec run(term(), Telixir.Peer.t(), (Telixir.Conversation.t() -> result), keyword()) ::
          {:ok, result} | {:error, Telixir.Error.t()}
        when result: term()
  def run(client, peer, fun, opts) when is_function(fun, 1) do
    with {:ok, conversation} <- open(client, peer, opts) do
      try do
        {:ok, fun.(conversation)}
      after
        close(conversation)
      end
    end
  end

  @doc "See `Telixir.Conversation.open/3`."
  @spec open(term(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Conversation.t()} | {:error, Telixir.Error.t()}
  def open(client, peer, opts) do
    opts = Options.new!(opts)

    with {:ok, {_input, chat_id}} <- Resolver.resolve(client, peer, opts.timeout),
         {:ok, pid} <- start(client, chat_id, opts) do
      fields = [client: client, chat_id: chat_id, peer: peer, pid: pid, timeout: opts.timeout]
      {:ok, struct!(@conversation, fields)}
    end
  end

  @doc "See `Telixir.Conversation.close/1`."
  @spec close(Telixir.Conversation.t()) :: :ok
  # Asked of the conversation itself, so it leaves the registry and hands back what it took
  # before it stops (see Telixir.Client.Conversation.Server).
  def close(%{__struct__: @conversation, pid: pid}), do: Server.close(pid)

  defp start(client, chat_id, opts) do
    args =
      Map.merge(opts, %{
        client: client,
        chat_id: chat_id,
        owner: self(),
        self_id: Client.self_id(client)
      })

    case DynamicSupervisor.start_child(Conversations.supervisor(), {Server, args}) do
      {:ok, pid} ->
        {:ok, pid}

      :ignore ->
        message = "a conversation is already open in chat #{chat_id} of this client"
        {:error, Telixir.Error.new(:conversation_open, message)}
    end
  end
end
