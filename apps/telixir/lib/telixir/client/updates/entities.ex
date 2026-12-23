defmodule Telixir.Client.Updates.Entities do
  @moduledoc """
  Cuts a batch's users and chats down to the ones each update names, before delivery.

  Telegram sends the users and chats of a whole batch together, and every update of the batch
  used to carry all of them. Each `send/2` to a subscriber copies its message, so a batch of
  100 updates with 100 users and 100 chats copied about 11 MB per subscriber. Trimmed, each
  update carries the few it names: the sender, the chat, the users an action mentions.

  The ids are found by walking the update for the fields Telegram uses to name a user
  (`user_id`, `from_id`'s peer, `inviter_id`, `via_bot_id`, ...) or a chat (`chat_id`,
  `channel_id`), and for the user lists of service actions (`users: [id]`). Entities small
  enough to copy cheaply (`@small` users and chats or fewer) aren't trimmed.
  """

  @user_keys [
    :user_id,
    :inviter_id,
    :actor_id,
    :bot_id,
    :via_bot_id,
    :admin_id,
    :kicked_by,
    :promoted_by
  ]
  @chat_keys [:chat_id, :channel_id]
  @small 4

  @typedoc "A batch's users and chats, as the updates engine delivers them."
  @type t :: %{users: [map()], chats: [map()]}

  @doc """
  Each delivery with only the users and chats its update names, when the batch has more than
  one update and more than a few entities; else the deliveries as they are.

      iex> ana = %{_: :user, id: 7}
      iex> bob = %{_: :user, id: 8}
      iex> others = for id <- 20..24, do: %{_: :user, id: id}
      iex> entities = %{users: [ana, bob | others], chats: []}
      iex> update = %{_: :updateNewMessage, message: %{peer_id: %{_: :peerUser, user_id: 7}}}
      iex> [{^update, trimmed}, _second] =
      ...>   Telixir.Client.Updates.Entities.trim([{update, entities}, {update, entities}])
      iex> trimmed
      %{users: [%{_: :user, id: 7}], chats: []}
  """
  @spec trim([{map(), t()}]) :: [{map(), t()}]
  def trim([_one] = deliveries), do: deliveries

  def trim(deliveries) do
    {trimmed, _index} = Enum.map_reduce(deliveries, nil, &trim_one/2)
    trimmed
  end

  # The updates of a batch share one entities term: it's measured and indexed once, and `===`
  # on the same term is a pointer compare.
  defp trim_one({update, entities}, {by_id, same} = index) when same === entities,
    do: {{update, named(update, entities, by_id)}, index}

  defp trim_one({update, %{users: users, chats: chats} = entities} = delivery, index) do
    if small?(users, chats) do
      {delivery, index}
    else
      by_id = by_id(users, chats)
      {{update, named(update, entities, by_id)}, {by_id, entities}}
    end
  end

  # A basic group and a channel can share an id: both are kept.
  defp by_id(users, chats),
    do: %{users: Map.new(users, &{&1.id, &1}), chats: Enum.group_by(chats, & &1.id)}

  defp named(update, entities, by_id) do
    {user_ids, chat_ids} = walk(update, {%{}, %{}})
    users = for {id, true} <- user_ids, user = by_id.users[id], do: user
    chats = for {id, true} <- chat_ids, chat <- Map.get(by_id.chats, id, []), do: chat
    %{entities | users: users, chats: chats}
  end

  defp small?(users, chats), do: length(users) + length(chats) <= @small

  defp walk(map, acc) when is_map(map) do
    map
    |> :maps.to_list()
    |> fields(acc)
  end

  defp walk(list, acc) when is_list(list), do: items(list, acc)
  defp walk(_other, acc), do: acc

  defp items([item | rest], acc), do: items(rest, walk(item, acc))
  defp items([], acc), do: acc

  # A loop over the fields as a list, by value first: most fields of a decoded message are
  # `nil`. A third faster than :maps.fold/3 with a clause per key (bench/delivery.exs).
  defp fields([{_key, nil} | rest], acc), do: fields(rest, acc)

  defp fields([{key, id} | rest], {users, chats}) when is_integer(id) and key in @user_keys,
    do: fields(rest, {Map.put(users, id, true), chats})

  defp fields([{key, id} | rest], {users, chats}) when is_integer(id) and key in @chat_keys,
    do: fields(rest, {users, Map.put(chats, id, true)})

  defp fields([{:users, [id | _more] = ids} | rest], {users, chats}) when is_integer(id),
    do: fields(rest, {Enum.reduce(ids, users, &Map.put(&2, &1, true)), chats})

  defp fields([{_key, value} | rest], acc), do: fields(rest, walk(value, acc))
  defp fields([], acc), do: acc
end
