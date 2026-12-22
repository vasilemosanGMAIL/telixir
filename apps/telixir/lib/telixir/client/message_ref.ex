defmodule Telixir.Client.MessageRef do
  @moduledoc """
  A message known by `{peer, id}`, for `Telixir.message/4`: the peer is resolved from the peer
  cache (or Telegram, once), in the caller's process, and the message is a `Telixir.Message`
  with only its client, chat and id.
  """

  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @doc """
  Runs `fun` with the message `{peer, id}` names, or returns the error resolving `peer`.
  Takes `:timeout` from `opts`.
  """
  @spec with(
          term(),
          {Telixir.Peer.t(), pos_integer()},
          keyword(),
          (Telixir.Message.t() -> result)
        ) ::
          result | {:error, Telixir.Error.t()}
        when result: term()
  def with(client, {peer, id}, opts, fun) when is_integer(id) and id > 0 do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, {_input, chat_id}} <- Resolver.resolve(client, peer, timeout) do
      fun.(%Telixir.Message{client: client, id: id, chat_id: chat_id})
    end
  end

  def with(_client, {_peer, id}, _opts, _fun),
    do: raise(ArgumentError, "a message id is a positive integer, got: #{inspect(id)}")
end
