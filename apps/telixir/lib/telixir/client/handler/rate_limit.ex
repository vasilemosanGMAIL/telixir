defmodule Telixir.Client.Handler.RateLimit do
  @moduledoc """
  The `:rate_limit` of a `Telixir.Handler`: at most `count` messages and button presses per sender
  in each window of `ms` milliseconds, counted in the sender's chat lane. A pure fixed
  window per sender, kept in the chat's worker, so it costs a map update per update.

  Entries of senders whose window has ended are dropped once the map holds more than
  `@prune_above` of them, so a busy group's map stays small.
  """

  @prune_above 1_000

  @typedoc "Each sender's window: when it started (monotonic ms) and how many came in it."
  @type t :: %{integer() => {integer(), pos_integer()}}

  @doc """
  Counts an update from `sender` at monotonic time `now` (ms): `{:ok, limits}` while within
  `{count, ms}`, `:limited` beyond it.
  """
  @spec check(t(), integer(), {pos_integer(), pos_integer()}, integer()) :: {:ok, t()} | :limited
  def check(limits, sender, {count, ms}, now) do
    case Map.get(limits, sender) do
      {start, seen} when now - start < ms and seen >= count ->
        :limited

      {start, seen} when now - start < ms ->
        {:ok, Map.put(limits, sender, {start, seen + 1})}

      _new_window ->
        pruned = prune(limits, ms, now)
        {:ok, Map.put(pruned, sender, {now, 1})}
    end
  end

  @doc """
  The sender a limit counts for a chat worker's `item`: who sent a message, or pressed a
  button; `:none` for other updates, which aren't counted.
  """
  @spec sender(tuple()) :: {:ok, integer()} | :none
  def sender({:message, %{message: message}, _entities, _self_id}),
    do: {:ok, Telixir.Peer.from_tl(Map.get(message, :from_id) || message.peer_id)}

  def sender({:callback, %{user_id: user_id}, _entities, _self_id}), do: {:ok, user_id}
  def sender(_item), do: :none

  @doc "Now, in monotonic milliseconds, as `check/4` counts."
  @spec now() :: integer()
  def now, do: System.monotonic_time(:millisecond)

  defp prune(limits, ms, now) when map_size(limits) > @prune_above,
    do: Map.reject(limits, fn {_sender, {start, _seen}} -> now - start >= ms end)

  defp prune(limits, _ms, _now), do: limits
end
