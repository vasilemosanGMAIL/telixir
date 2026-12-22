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

  # The updates of a batch share one entities term: it's indexed once, and `===` on the same
  # term is a pointer compare.
  defp trim_one({update, %{users: users, chats: chats} = entities} = delivery, index) do
    if small?(users, chats) do
      {delivery, index}
    else
      {by_id, _same} = index = index_of(entities, index)
      {user_ids, chat_ids} = walk(update, {%{}, %{}})
      kept_users = for {id, true} <- user_ids, user = by_id.users[id], do: user
      kept_chats = for {id, true} <- chat_ids, chat <- Map.get(by_id.chats, id, []), do: chat
      {{update, %{entities | users: kept_users, chats: kept_chats}}, index}
    end
  end

  defp index_of(entities, {_by_id, same} = index) when same === entities, do: index

  defp index_of(%{users: users, chats: chats} = entities, _other) do
    # A basic group and a channel can share an id: both are kept.
    by_id = %{users: Map.new(users, &{&1.id, &1}), chats: Enum.group_by(chats, & &1.id)}
    {by_id, entities}
  end

  defp small?(users, chats), do: length(users) + length(chats) <= @small

  defp walk(map, acc) when is_map(map), do: :maps.fold(&field/3, acc, map)
  defp walk(list, acc) when is_list(list), do: Enum.reduce(list, acc, &walk/2)
  defp walk(_other, acc), do: acc

  defp field(key, id, {users, chats}) when key in @user_keys and is_integer(id),
    do: {Map.put(users, id, true), chats}

  defp field(key, id, {users, chats}) when key in @chat_keys and is_integer(id),
    do: {users, Map.put(chats, id, true)}

  defp field(:users, [id | _rest] = ids, {users, chats}) when is_integer(id),
    do: {Enum.reduce(ids, users, &Map.put(&2, &1, true)), chats}

  defp field(_key, value, acc) when is_map(value) or is_list(value), do: walk(value, acc)
  defp field(_key, _value, acc), do: acc
end
