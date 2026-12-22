defmodule Telixir.Client.Updates.Early do
  @moduledoc """
  Where the sequences start when updates come before the engine knows where they stand: during
  a login, until `updates.getState` is answered. Pure, for `Telixir.Client.Updates`.

  The answer may already count those updates. Starting from it would drop them as duplicates,
  and no difference would bring them back. So the engine holds them, and notes here the
  position just before the earliest of each sequence. The sequences start there, and the held
  updates then apply as usual. If that doesn't reach the server's state (`behind?/2`), one got
  lost on the way, and `updates.getDifference` brings it.

  Channels need none of this: a channel starts at its first update.
  """

  alias Telixir.Client.Updates.Kind
  alias Telixir.Client.Updates.Sync

  @typedoc "The earliest position seen of each common sequence; empty when none was."
  @type t :: %{optional(:pts | :qts | :seq) => non_neg_integer()}

  @doc "Nothing seen."
  @spec new() :: %{}
  def new, do: %{}

  @doc """
  Notes the positions before the updates of `object`.

      iex> alias Telixir.Client.Updates.Early
      iex> update = %{_: :updateDeleteMessages, messages: [1, 2], pts: 12, pts_count: 2}
      iex> early = Early.note(Early.new(), %{_: :updateShort, update: update})
      iex> early
      %{pts: 10}
      iex> Early.note(early, %{_: :updateShort, update: %{update | pts: 14}})
      %{pts: 10}
  """
  @spec note(t(), map()) :: t()
  def note(early, object) do
    case Kind.of_updates(object, nil) do
      {:single, update, _entities} ->
        note_update(update, early)

      {:container, updates, _entities, seq_start, _seq, _date} ->
        noted = earliest(early, :seq, seq_start, 1)
        Enum.reduce(updates, noted, &note_update/2)

      _no_position ->
        early
    end
  end

  @doc """
  Whether `object` is the account's, and so worth holding before the client knows who is
  logged in. A logged-out client gets only updates outside every sequence
  (`updateLoginToken`).
  """
  @spec account?(map()) :: boolean()
  def account?(%{_: :updateShort, update: update}), do: Kind.sequence(update) != :none
  def account?(_object), do: true

  @doc """
  The state to start from: the server's, or earlier where `early` says so.

      iex> server = %{pts: 12, qts: 0, seq: 3, date: 1}
      iex> Telixir.Client.Updates.Early.start(%{pts: 10, seq: 5}, server)
      %{pts: 10, qts: 0, seq: 3, date: 1}
  """
  @spec start(t(), map()) :: map()
  def start(early, server), do: Map.merge(server, early, fn _key, at, seen -> min(at, seen) end)

  @doc "Whether `sync` hasn't reached the `server`'s state."
  @spec behind?(Sync.t(), map()) :: boolean()
  def behind?(sync, server) do
    sync.pts.local < server.pts or sync.qts.local < server.qts or sync.seq.local < server.seq
  end

  defp note_update(update, early) do
    case Kind.sequence(update) do
      {:pts, pts, count} -> earliest(early, :pts, pts, count)
      {:qts, qts} -> earliest(early, :qts, qts, 1)
      _channel_or_none -> early
    end
  end

  # 0 means "not numbered".
  defp earliest(early, key, number, count) when number > 0 and number >= count,
    do: Map.update(early, key, number - count, &min(&1, number - count))

  defp earliest(early, _key, _number, _count), do: early
end
