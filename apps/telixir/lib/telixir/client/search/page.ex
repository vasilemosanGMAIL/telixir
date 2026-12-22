defmodule Telixir.Client.Search.Page do
  @moduledoc """
  One page of `Telixir.Client.Search`: the `Telixir.Message` structs it gives, and where the next page
  starts: after the last message, at its rate, chat and id.
  """

  alias Telixir.Client.Resolver

  @doc "The messages of a page (up to what is `left`), and the search's next state."
  @spec next(map(), map(), [map()]) :: {[Telixir.Message.t()], map()}
  def next(state, result, raw) do
    entities = Telixir.Message.index_entities(%{users: result.users, chats: result.chats})

    messages =
      for message <- raw,
          built = Telixir.Message.from_tl(message, entities, state.client, state.self_id),
          built != nil,
          do: built

    given = if state.left == :infinity, do: messages, else: Enum.take(messages, state.left)
    left = if state.left == :infinity, do: :infinity, else: state.left - length(given)
    last = List.last(raw)

    next = %{
      state
      | rate: Map.get(result, :next_rate) || state.rate,
        offset_peer: offset_peer(state, last),
        offset_id: last.id,
        left: left,
        done?: complete?(result)
    }

    {given, next}
  end

  # A slice without next_rate has no page after it.
  defp complete?(%{_: :"messages.messagesSlice"} = slice), do: Map.get(slice, :next_rate) == nil
  defp complete?(_whole), do: true

  defp offset_peer(state, %{peer_id: peer}) do
    case Resolver.resolve(state.client, Telixir.Peer.from_tl(peer), state.opts[:timeout]) do
      {:ok, {input, _id}} -> input
      {:error, error} -> raise error
    end
  end
end
