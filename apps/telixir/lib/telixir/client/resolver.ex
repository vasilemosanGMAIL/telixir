defmodule Telixir.Client.Resolver do
  @moduledoc """
  Turns any `Telixir.Peer` form into the `InputPeer` a request needs, in the caller's process.

  The peer cache (`Telixir.Client.Peers`) answers first, with ETS reads only. A username or phone it
  doesn't know is asked from Telegram (`contacts.resolveUsername`, `contacts.resolvePhone`),
  whose answer `Telixir.Client.Requests` stores in the cache, so the next lookup is local. An id the
  cache doesn't know can't be asked for: Telegram needs its access hash.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Lookup
  alias Telixir.Client.Peers
  alias Telixir.Client.Requests

  @typedoc "A resolved peer: its `InputPeer` and its Bot API style id (`Telixir.Peer`)."
  @type resolved :: {map(), integer()}

  @doc """
  Resolves `peer` for `client`. `timeout` bounds the request to Telegram, when one is needed.
  """
  @spec resolve(term(), Telixir.Peer.t(), timeout()) ::
          {:ok, resolved()} | {:error, Telixir.Error.t()}
  def resolve(_client, %Telixir.User{id: id, access_hash: hash}, _timeout) when is_integer(hash),
    do: {:ok, {%{_: :inputPeerUser, user_id: id, access_hash: hash}, id}}

  def resolve(client, %Telixir.Chat{id: id, access_hash: hash}, timeout) do
    case Telixir.Peer.split_id(id) do
      {:channel, channel_id} when is_integer(hash) ->
        {:ok, {%{_: :inputPeerChannel, channel_id: channel_id, access_hash: hash}, id}}

      _chat_or_unknown_hash ->
        resolve(client, id, timeout)
    end
  end

  def resolve(client, %Telixir.User{id: id}, timeout), do: resolve(client, id, timeout)
  def resolve(client, %Telixir.Message{chat_id: id}, timeout), do: resolve(client, id, timeout)
  def resolve(client, %Telixir.Callback{chat_id: id}, timeout), do: resolve(client, id, timeout)

  def resolve(client, id, _timeout) when is_integer(id) and id != 0 do
    with {:ok, peers} <- Lookup.peers(client) do
      case cached(peers, Telixir.Peer.split_id(id)) do
        {:error, %Telixir.Error{type: :peer_unknown}} = unknown when id > 0 ->
          self_or(client, id, unknown)

        found ->
          found
      end
    end
  end

  def resolve(client, text, timeout) when is_binary(text) do
    case Telixir.Peer.parse(text) do
      :self -> self_peer(client)
      {:phone, digits} -> by_phone(client, digits, timeout)
      {:username, name} -> by_username(client, name, timeout)
      :error -> invalid(text)
    end
  end

  def resolve(_client, other, _timeout), do: invalid(other)

  # --- lookups -------------------------------------------------------------------------------

  # Your own id (a message in Saved Messages, say) isn't in the cache: it's "me". Asked
  # only when the cache doesn't know the id, so a lookup that finds it costs nothing more.
  defp self_or(client, id, unknown) do
    case Client.user_id(client) do
      ^id -> {:ok, {%{_: :inputPeerSelf}, id}}
      _other -> unknown
    end
  end

  defp self_peer(client) do
    case Client.user_id(client) do
      id when is_integer(id) -> {:ok, {%{_: :inputPeerSelf}, id}}
      nil -> {:error, Telixir.Error.new(:unauthorized, "the client isn't logged in")}
      {:error, error} -> {:error, error}
    end
  end

  defp by_username(client, name, timeout) do
    with {:ok, peers} <- Lookup.peers(client) do
      case Peers.username(peers, name) do
        {:ok, key} -> cached(peers, key)
        :error -> ask(client, peers, %{_: :"contacts.resolveUsername", username: name}, timeout)
      end
    end
  end

  defp by_phone(client, digits, timeout) do
    with {:ok, peers} <- Lookup.peers(client) do
      case Peers.phone(peers, digits) do
        {:ok, key} -> cached(peers, key)
        :error -> ask(client, peers, %{_: :"contacts.resolvePhone", phone: digits}, timeout)
      end
    end
  end

  # Requests stores the answer's users and chats in the cache; the peer is then looked up there.
  defp ask(client, peers, request, timeout) do
    with {:ok, %{peer: peer}} <- Requests.invoke(client, request, timeout: timeout) do
      id = Telixir.Peer.from_tl(peer)
      cached(peers, Telixir.Peer.split_id(id))
    end
  end

  defp cached(peers, {kind, raw_id} = key) do
    case Peers.input_peer(peers, key) do
      {:ok, input} -> {:ok, {input, Telixir.Peer.id(kind, raw_id)}}
      :error -> unknown(kind, raw_id)
    end
  end

  defp unknown(kind, raw_id) do
    message =
      "#{kind} #{raw_id} isn't in the peer cache: Telegram needs its access hash. Use its " <>
        "@username or phone, or a message or chat it came from"

    {:error, Telixir.Error.new(:peer_unknown, message)}
  end

  # The value isn't in the message: it may be a phone number.
  defp invalid(_peer) do
    message =
      ~s(not a peer: expected "me", "@username", a t.me link, "+phone", an id, ) <>
        "or a Telixir.User, Telixir.Chat, Telixir.Message or Telixir.Callback"

    {:error, Telixir.Error.new(:peer_invalid, message)}
  end
end
