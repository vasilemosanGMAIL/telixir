defmodule Telixir.Client.Updates.Sync do
  @moduledoc """
  The pure state of one account's updates engine: the common `pts`, `qts` and `seq`
  sequences, one `pts` sequence per channel (all `Telixir.Client.Updates.Box`es) and the last
  `date`, plus how incoming updates and `updates.getDifference` /
  `updates.getChannelDifference` results move them
  ([spec](https://core.telegram.org/api/updates)).

  Every function returns the updates to deliver, in order, as `{update, entities}` pairs, and
  the actions the engine must take.

  Channels: the first update of a channel the account hasn't seen yet sets its position. A
  channel is `stale` from `updateChannelTooLong` until a final channel difference arrives;
  `waiting` lists the channels with a gap, so checking for gaps doesn't walk every channel.
  """

  alias Telixir.Client.Updates.Box
  alias Telixir.Client.Updates.Kind

  @enforce_keys [:pts, :qts, :seq, :date, :self_id]
  defstruct [:pts, :qts, :seq, :date, :self_id, channels: %{}, waiting: %{}, stale: %{}]

  @typedoc "One account's sequences."
  @type t :: %__MODULE__{
          pts: Box.t(delivery()),
          qts: Box.t(delivery()),
          seq: Box.t({[map()], Kind.entities(), integer()}),
          date: integer(),
          self_id: integer() | nil,
          channels: %{integer() => Box.t(delivery())},
          waiting: %{integer() => true},
          stale: %{integer() => true}
        }

  @typedoc "An update to deliver, with the users and chats it refers to."
  @type delivery :: {map(), Kind.entities()}

  @typedoc """
  What the engine must do next: `updates.getDifference`, or `updates.getChannelDifference`
  for a channel.
  """
  @type action :: :difference | {:channel_difference, integer()}

  @typedoc "What every function returns."
  @type result :: {[delivery()], t(), [action()]}

  @doc "Starts from a saved or fetched state (`updates.state` or `Telixir.Storage.Data` updates)."
  @spec new(Telixir.Storage.Data.updates_state() | map(), integer() | nil) :: t()
  def new(%{pts: pts, qts: qts, seq: seq, date: date} = state, self_id) do
    saved_channels = Map.get(state, :channels, %{})

    %__MODULE__{
      pts: Box.new(pts),
      qts: Box.new(qts),
      seq: Box.new(seq),
      date: date,
      self_id: self_id,
      channels: Map.new(saved_channels, fn {id, local} -> {id, Box.new(local)} end)
    }
  end

  @doc "What to save: where the sequences stand."
  @spec saved(t()) :: Telixir.Storage.Data.updates_state()
  def saved(%__MODULE__{} = sync) do
    %{
      pts: sync.pts.local,
      qts: sync.qts.local,
      seq: sync.seq.local,
      date: sync.date,
      channels: Map.new(sync.channels, fn {id, box} -> {id, box.local} end)
    }
  end

  @doc "Whether any sequence waits for a gap to fill, or a channel for its difference."
  @spec gap?(t()) :: boolean()
  def gap?(%__MODULE__{waiting: waiting, stale: stale} = sync),
    do: common_gap?(sync) or map_size(waiting) > 0 or map_size(stale) > 0

  @doc "The differences to fetch now: one for the common sequences, one per channel."
  @spec gaps(t()) :: [action()]
  def gaps(%__MODULE__{} = sync) do
    common = if common_gap?(sync), do: [:difference], else: []

    channels = Map.merge(sync.waiting, sync.stale)
    common ++ for({id, true} <- channels, do: {:channel_difference, id})
  end

  @doc "Where channel `id` stands, or `nil` when the account hasn't seen it."
  @spec channel_pts(t(), integer()) :: integer() | nil
  def channel_pts(%__MODULE__{channels: channels}, id) do
    case channels do
      %{^id => box} -> box.local
      _unknown -> nil
    end
  end

  @doc "Handles one incoming `Updates` object (pushed by the server or returned by a request)."
  @spec handle(t(), map()) :: result()
  def handle(%__MODULE__{} = sync, object) do
    case Kind.of_updates(object, sync.self_id) do
      {:single, update, entities} ->
        inner(sync, [update], entities)

      {:container, updates, entities, 0, _seq, _date} ->
        inner(sync, updates, entities)

      {:container, _updates, _entities, _start, _seq, _date} = container ->
        ordered(sync, container)

      {:too_long} ->
        {[], sync, [:difference]}

      {:unknown, _name} ->
        {[], sync, [:difference]}
    end
  end

  @doc """
  Applies an `updates.getDifference` result. `:difference` asks for the next slice, and
  follows `updates.differenceTooLong` (the account was away too long): the common `pts` moves
  to the one it gives, skipping what's too old, and the difference continues from there.
  """
  @spec difference(t(), map()) :: result()
  def difference(sync, %{_: :"updates.differenceEmpty", date: date, seq: seq}) do
    {ready, box} = Box.reset(sync.seq, seq)
    containers(%{sync | seq: box, date: date}, ready)
  end

  def difference(sync, %{_: :"updates.difference"} = result),
    do: catch_up(sync, result, result.state, [])

  def difference(sync, %{_: :"updates.differenceSlice"} = result),
    do: catch_up(sync, result, result.intermediate_state, [:difference])

  def difference(sync, %{_: :"updates.differenceTooLong", pts: pts}) do
    {ready, box} = Box.reset(sync.pts, pts)
    {ready, %{sync | pts: box}, [:difference]}
  end

  @doc """
  Applies an `updates.getChannelDifference` result for channel `id`. A result that isn't
  `final` asks for more. `channelDifferenceTooLong` skips to the channel's current position
  and delivers `updateChannelTooLong` (`channel_id`, `pts`), so subscribers know messages were
  skipped and can load the history themselves.
  """
  @spec channel_difference(t(), integer(), map()) :: result()
  def channel_difference(sync, id, %{_: :"updates.channelDifferenceEmpty"} = result),
    do: channel_reset(sync, id, result, [])

  def channel_difference(sync, id, %{_: :"updates.channelDifference"} = result) do
    entities = %{users: result.users, chats: result.chats}

    messages =
      for message <- result.new_messages,
          do: {%{_: :updateNewChannelMessage, message: message, pts: 0, pts_count: 0}, entities}

    others = for update <- result.other_updates, do: {update, entities}
    channel_reset(sync, id, result, messages ++ others)
  end

  def channel_difference(sync, id, %{_: :"updates.channelDifferenceTooLong"} = result) do
    pts = Map.get(result.dialog, :pts) || channel_pts(sync, id) || 0
    notice = %{_: :updateChannelTooLong, channel_id: id, pts: pts}
    entities = %{users: result.users, chats: result.chats}
    channel_reset(sync, id, Map.put(result, :pts, pts), [{notice, entities}])
  end

  @doc """
  Stops following channel `id` (left, banned, or no way to fetch its difference): what waited
  for a gap is delivered as it is, and the channel's next update starts it again.
  """
  @spec forget_channel(t(), integer()) :: result()
  def forget_channel(%__MODULE__{} = sync, id) do
    case Map.pop(sync.channels, id) do
      {nil, _channels} ->
        {[], sync, []}

      {box, channels} ->
        {Box.flush(box), %{settled(sync, id) | channels: channels}, []}
    end
  end

  @doc "Moves the common sequences to a state from the server (`updates.getState`)."
  @spec reset(t(), map()) :: result()
  def reset(%__MODULE__{} = sync, %{pts: pts, qts: qts, seq: seq, date: date}) do
    {from_pts, pts_box} = Box.reset(sync.pts, pts)
    {from_qts, qts_box} = Box.reset(sync.qts, qts)
    {ready, seq_box} = Box.reset(sync.seq, seq)
    next = %{sync | pts: pts_box, qts: qts_box, seq: seq_box, date: date}
    {more, final, actions} = containers(next, ready)
    {from_pts ++ from_qts ++ more, final, actions}
  end

  defp common_gap?(sync), do: Box.gap?(sync.pts) or Box.gap?(sync.qts) or Box.gap?(sync.seq)

  defp catch_up(sync, result, state, actions) do
    entities = %{users: result.users, chats: result.chats}
    messages = for message <- result.new_messages, do: {from_difference(message), entities}

    # Common updates in a difference are already in order; channel ones still go through
    # their channel's box, and updateChannelTooLong asks for that channel's difference.
    {others, with_channels, found} =
      Enum.reduce(result.other_updates, {[], sync, []}, &missed(&1, entities, &2))

    {buffered, next, more} = reset(with_channels, state)

    {messages ++ :lists.reverse(others) ++ buffered, next,
     actions ++ :lists.reverse(found) ++ more}
  end

  defp missed(update, entities, {out, sync, actions} = acc) do
    case Kind.sequence(update) do
      {:channel, _id, _pts, _count} = kind -> step(kind, update, entities, acc)
      {:channel_too_long, _id, _pts} = kind -> step(kind, update, entities, acc)
      _common_or_none -> {[{update, entities} | out], sync, actions}
    end
  end

  # New messages in a difference come without their update; pts 0 marks them as caught up.
  defp from_difference(message),
    do: %{_: :updateNewMessage, message: message, pts: 0, pts_count: 0}

  defp ordered(sync, {:container, updates, entities, seq_start, seq, date}) do
    {ready, box} = Box.push(sync.seq, seq, seq - seq_start + 1, {updates, entities, date})
    containers(%{sync | seq: box}, ready)
  end

  # Each container's output is collected, then flattened once: `++` in the reduce copied what
  # came before for every container.
  defp containers(sync, ready) do
    {outs, next, extras} =
      Enum.reduce(ready, {[], sync, []}, fn {updates, entities, date}, {outs, acc, extras} ->
        {more, next, extra} = inner(%{acc | date: max(acc.date, date)}, updates, entities)
        {[more | outs], next, [extra | extras]}
      end)

    {flatten(outs), next, flatten(extras)}
  end

  defp flatten(reversed) do
    in_order = :lists.reverse(reversed)
    Enum.concat(in_order)
  end

  defp inner(sync, updates, entities) do
    {out, next, actions} =
      Enum.reduce(updates, {[], sync, []}, fn update, acc ->
        kind = Kind.sequence(update)
        step(kind, update, entities, acc)
      end)

    {:lists.reverse(out), next, :lists.reverse(actions)}
  end

  # `out` and `actions` are built newest first.
  defp step({:pts, pts, count}, update, entities, {out, sync, actions}) do
    {ready, box} = Box.push(sync.pts, pts, count, {update, entities})
    {:lists.reverse(ready, out), %{sync | pts: box}, actions}
  end

  defp step({:qts, qts}, update, entities, {out, sync, actions}) do
    {ready, box} = Box.push(sync.qts, qts, 1, {update, entities})
    {:lists.reverse(ready, out), %{sync | qts: box}, actions}
  end

  # A channel seen for the first time starts where its first update does.
  defp step({:channel, id, pts, count}, update, entities, {out, sync, actions}) do
    box = Map.get_lazy(sync.channels, id, fn -> Box.new(pts - count) end)
    {ready, next} = Box.push(box, pts, count, {update, entities})
    {:lists.reverse(ready, out), put_channel(sync, id, next), actions}
  end

  defp step({:channel_too_long, id, pts}, update, entities, {out, sync, actions}) do
    case too_long(sync, id, pts) do
      {:fetch, marked} -> {out, marked, [{:channel_difference, id} | actions]}
      # No position to fetch from: pass the news on to subscribers.
      :unknown -> {[{update, entities} | out], sync, actions}
    end
  end

  defp step(:none, update, entities, {out, sync, actions}),
    do: {[{update, entities} | out], sync, actions}

  # A channel with news: fetched from where it stands, or from the pts the server gave.
  defp too_long(%__MODULE__{channels: channels} = sync, id, _pts) when is_map_key(channels, id),
    do: {:fetch, stale(sync, id)}

  defp too_long(sync, id, pts) when is_integer(pts) do
    known = put_channel(sync, id, Box.new(pts))
    {:fetch, stale(known, id)}
  end

  defp too_long(_sync, _id, nil), do: :unknown

  defp stale(sync, id), do: %{sync | stale: Map.put(sync.stale, id, true)}

  # Stores a channel's box and whether it waits for a gap.
  defp put_channel(sync, id, box) do
    waiting =
      if Box.gap?(box),
        do: Map.put(sync.waiting, id, true),
        else: Map.delete(sync.waiting, id)

    %{sync | channels: Map.put(sync.channels, id, box), waiting: waiting}
  end

  defp settled(sync, id),
    do: %{sync | waiting: Map.delete(sync.waiting, id), stale: Map.delete(sync.stale, id)}

  defp channel_reset(sync, id, result, delivered) do
    box = Map.get_lazy(sync.channels, id, fn -> Box.new(result.pts) end)
    {ready, next} = Box.reset(box, result.pts)
    updated = put_channel(sync, id, next)

    if Map.get(result, :final) == true do
      {delivered ++ ready, %{updated | stale: Map.delete(updated.stale, id)}, []}
    else
      {delivered ++ ready, updated, [{:channel_difference, id}]}
    end
  end
end
