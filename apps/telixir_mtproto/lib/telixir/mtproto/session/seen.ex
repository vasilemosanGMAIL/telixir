defmodule Telixir.MTProto.Session.Seen do
  @moduledoc """
  The server message ids a session has handled, so a message that comes again is dropped.

  The spec asks clients to keep the ids of the last messages received and to ignore a message
  whose id is one of them, or lower than all of them. That stops a recorded packet from being
  replayed into the session. It also drops the server's own resends of a message we handled
  but whose ack it didn't get yet (`Telixir.MTProto.Session.Inbox` acks those again).

  A container's inner messages are kept too, next to its own id: the server may send one again
  in another container, and `statuses/2` must know them. Packets from other sessions are
  already dropped by session id.

  Below the kept ids there's no telling a message handled long ago from one that never came:
  `check/2` says `:old`, and `Telixir.MTProto.Session.Inbox` decides.

  There's no clock window (ignore ids over 300 s old or 30 s ahead): the clock offset is only
  corrected by a server message, which such a window could drop if the local clock drifted.
  The window of ids covers the same replays without the clock.

  ## Layout

  The ids are a list sorted newest first, with a count and a floor. Server ids mostly arrive
  in increasing order, so the usual check is one comparison with the head and a cons. An id
  that arrives a little late is inserted after the few ids above it. Once the list holds 512
  ids, it's cut back to the newest 256 and the highest id cut becomes the floor: anything at
  or below it is old. So between 256 and 512 ids are kept, and trimming costs about
  one list cell per id. Measured in `bench/session_bookkeeping.exs`: about 13 times faster,
  and 12 times less garbage, than a `:gb_sets` window.

  The ids are kept as offsets from the first one seen (the base). A server message id is
  the Unix time shifted left by 32 bits, about 2^62, which the VM stores as a 3-word bignum
  on the heap, besides the list cell. Offsets stay small integers, kept in the cell itself,
  for some 4 years of ids (2^59 / 2^32 seconds), so a full window of 512 ids takes 8 KB
  instead of 16 KB. An offset that doesn't fit is still right, only bigger.
  """

  @keep 256
  @trim 2 * @keep

  @typedoc """
  The ids seen so far, as offsets from the base, newest first, with their count and the floor
  (an offset too); `nil` at first.
  """
  @type t :: {pos_integer(), integer() | nil, integer(), [integer(), ...]} | nil

  @doc """
  Checks one server message id. Returns `{:new, seen}` with the id added, `:seen` when it
  was handled already, or `:old` when it's older than every id kept.

      iex> {:new, seen} = Telixir.MTProto.Session.Seen.check(nil, 5)
      iex> {:new, seen} = Telixir.MTProto.Session.Seen.check(seen, 13)
      iex> {:new, seen} = Telixir.MTProto.Session.Seen.check(seen, 9)
      iex> Telixir.MTProto.Session.Seen.check(seen, 9)
      :seen
  """
  @spec check(t(), integer()) :: {:new, t()} | :seen | :old
  def check(nil, id), do: {:new, {1, nil, id, [0]}}
  def check({count, floor, base, ids}, id), do: offset(count, floor, base, ids, id - base)

  # One subtraction per check: on two bignums, it costs more than the rest.
  defp offset(_count, floor, _base, _ids, offset) when floor != nil and offset <= floor,
    do: :old

  defp offset(count, floor, base, [newest | _older] = ids, offset) when offset > newest,
    do: {:new, trim(count + 1, floor, base, [offset | ids])}

  defp offset(count, floor, base, ids, offset) do
    case insert(ids, offset, []) do
      :seen -> :seen
      inserted -> {:new, trim(count + 1, floor, base, inserted)}
    end
  end

  @doc "Whether the message `id` is known to have been handled."
  @spec member?(t(), integer()) :: boolean()
  def member?(nil, _id), do: false
  def member?({_count, _floor, base, ids}, id), do: :lists.member(id - base, ids)

  @doc """
  The `msgs_state_info` byte of each of the server's messages `msg_ids`, in order: 4 received,
  2 not received, 3 not received and newer than all that were, 1 nothing known (too old, or
  not one of the server's ids, which are odd).

      iex> {:new, seen} = Telixir.MTProto.Session.Seen.check(nil, 5)
      iex> {:new, seen} = Telixir.MTProto.Session.Seen.check(seen, 13)
      iex> Telixir.MTProto.Session.Seen.statuses(seen, [5, 9, 13, 17, 8])
      <<4, 2, 4, 3, 1>>
  """
  @spec statuses(t(), [integer()]) :: binary()
  def statuses(nil, msg_ids), do: for(id <- msg_ids, into: <<>>, do: <<unseen(id)>>)

  def statuses({_count, floor, base, [newest | _older] = ids}, msg_ids) do
    known = Map.from_keys(ids, [])
    for id <- msg_ids, into: <<>>, do: <<status(id, id - base, {known, floor, newest})>>
  end

  defp unseen(id) when rem(id, 2) == 1, do: 3
  defp unseen(_id), do: 1

  defp status(id, _offset, _window) when rem(id, 2) != 1, do: 1
  defp status(_id, offset, {known, _floor, _newest}) when is_map_key(known, offset), do: 4
  defp status(_id, offset, {_known, _floor, newest}) when offset > newest, do: 3
  defp status(_id, offset, {_known, floor, _new}) when floor != nil and offset <= floor, do: 1
  defp status(_id, _offset, _window), do: 2

  defp insert([id | _older], id, _newer), do: :seen

  defp insert([higher | older], id, newer) when higher > id,
    do: insert(older, id, [higher | newer])

  defp insert(older, id, newer), do: :lists.reverse(newer, [id | older])

  defp trim(@trim, _floor, base, ids) do
    {kept, [floor | _cut]} = :lists.split(@keep, ids)
    {@keep, floor, base, kept}
  end

  defp trim(count, floor, base, ids), do: {count, floor, base, ids}
end
