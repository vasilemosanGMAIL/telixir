defmodule Telixir.Client.Members.Target do
  @moduledoc """
  The peers member requests act on: a group or channel (`chat/3`) and a user (`user/3`),
  resolved by `Telixir.Client.Resolver` into the input objects Telegram's requests take.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @typedoc """
  A group or channel: `{:channel, input_channel, id}` or `{:chat, chat_id, id}` (`chat_id`
  as TL has it, `id` Bot API style).
  """
  @type chat :: {:channel, map(), integer()} | {:chat, integer(), integer()}

  @typedoc "A user: their `InputPeer`, `InputUser` and id."
  @type user :: {map(), map(), integer()}

  @doc "The group or channel `peer` names, before `deadline` (`Telixir.Client.Requests.deadline/1`)."
  @spec chat(term(), Telixir.Peer.t(), integer() | :infinity) ::
          {:ok, chat()} | {:error, Telixir.Error.t()}
  def chat(client, peer, deadline) do
    case Resolver.resolve(client, peer, Requests.left(deadline)) do
      {:ok, {%{_: :inputPeerChannel, channel_id: channel_id, access_hash: hash}, id}} ->
        {:ok, {:channel, %{_: :inputChannel, channel_id: channel_id, access_hash: hash}, id}}

      {:ok, {%{_: :inputPeerChat, chat_id: chat_id}, id}} ->
        {:ok, {:chat, chat_id, id}}

      {:ok, {_input, id}} ->
        {:error, Telixir.Error.new(:peer_invalid, "#{id} isn't a group or channel")}

      {:error, _error} = error ->
        error
    end
  end

  @doc "The user `peer` names, before `deadline`."
  @spec user(term(), Telixir.Peer.t(), integer() | :infinity) ::
          {:ok, user()} | {:error, Telixir.Error.t()}
  def user(client, peer, deadline) do
    case Resolver.resolve(client, peer, Requests.left(deadline)) do
      {:ok, {%{_: :inputPeerUser, user_id: user_id, access_hash: hash} = input, id}} ->
        {:ok, {input, %{_: :inputUser, user_id: user_id, access_hash: hash}, id}}

      {:ok, {%{_: :inputPeerSelf} = input, id}} ->
        {:ok, {input, %{_: :inputUserSelf}, id}}

      {:ok, {_input, id}} ->
        {:error, Telixir.Error.new(:peer_invalid, "#{id} isn't a user")}

      {:error, _error} = error ->
        error
    end
  end

  @doc "Both, for a request about `user_peer` in `chat_peer`."
  @spec both(term(), Telixir.Peer.t(), Telixir.Peer.t(), integer() | :infinity) ::
          {:ok, chat(), user()} | {:error, Telixir.Error.t()}
  def both(client, chat_peer, user_peer, deadline) do
    with {:ok, chat} <- chat(client, chat_peer, deadline),
         {:ok, user} <- user(client, user_peer, deadline) do
      {:ok, chat, user}
    end
  end
end
