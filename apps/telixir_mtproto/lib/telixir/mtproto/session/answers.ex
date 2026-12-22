defmodule Telixir.MTProto.Session.Answers do
  @moduledoc """
  Answers the server announced but this session hasn't received, to ask for with
  `msg_resend_req`.

  Instead of sending a large answer again, the server may send `msg_detailed_info`, which
  names it. An ack says "received", so an answer that never arrived must not be acked: the
  server would drop it, and its caller would wait for nothing. It's asked for instead
  (`Telixir.MTProto.Session.Inbox`).

  Each answer is asked for up to 3 times, 5 and 10 seconds apart, and given up 20 seconds after
  the last. At most 1,024 are waited for at once. Its request isn't sent again under a new
  message id then: the server may have run it already. The caller gets the answer if it still
  comes, or its timeout.

  Times are monotonic milliseconds, passed in.
  """

  @max_asks 3
  @first_wait 5_000
  @max_waiting 1_024

  @typedoc """
  By the answer's message id: the request it answers (`nil` for a message that isn't an
  answer), how often it was asked for, and when to look at it next.
  """
  @type t :: %{integer() => {integer() | nil, non_neg_integer(), integer()}}

  @doc """
  Notes an answer to ask for. Returns `:known` when it's waited for already, or when too many
  are.
  """
  @spec want(t(), integer(), integer() | nil, integer()) :: {:new, t()} | :known
  def want(wanted, answer_id, _req_msg_id, _now)
      when is_map_key(wanted, answer_id) or map_size(wanted) >= @max_waiting,
      do: :known

  def want(wanted, answer_id, req_msg_id, now),
    do: {:new, Map.put(wanted, answer_id, {req_msg_id, 0, now})}

  @doc """
  The answers to ask for at `now`, those left to wait for, and the ms until the next look
  (`nil` when none is left). An answer whose request isn't in `pending` any more (its caller
  gave up, or it was sent again) is dropped.
  """
  @spec due(t(), map(), integer()) :: {[integer()], t(), non_neg_integer() | nil}
  def due(wanted, pending, now) do
    {ask, left} = Enum.reduce(wanted, {[], %{}}, &step(&1, &2, pending, now))
    {:lists.sort(ask), left, next_look(left, now)}
  end

  defp step({_id, {req_msg_id, _asks, _at}}, acc, pending, _now)
       when req_msg_id != nil and not is_map_key(pending, req_msg_id),
       do: acc

  defp step({id, {_req_msg_id, _asks, at} = entry}, {ask, left}, _pending, now) when at > now,
    do: {ask, Map.put(left, id, entry)}

  defp step({_id, {_req_msg_id, @max_asks, _at}}, acc, _pending, _now), do: acc

  defp step({id, {req_msg_id, asks, _at}}, {ask, left}, _pending, now) do
    wait = @first_wait * Bitwise.bsl(1, asks)
    {[id | ask], Map.put(left, id, {req_msg_id, asks + 1, now + wait})}
  end

  defp next_look(left, _now) when left == %{}, do: nil

  defp next_look(left, now) do
    times = for {_id, {_req_msg_id, _asks, at}} <- left, do: at
    Enum.min(times) - now
  end
end
