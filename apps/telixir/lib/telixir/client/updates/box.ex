defmodule Telixir.Client.Updates.Box do
  @moduledoc """
  One of Telegram's update sequences ([spec](https://core.telegram.org/api/updates)): the
  common `pts`, `qts`, or the `seq` of `updates` containers.

  An item numbered `number` that covers `count` steps starts at `number - count`:

    * it **applies** when it starts at `local` (then `local` becomes `number`),
    * it's a **duplicate** when it starts below `local`,
    * it's **pending** when it starts above `local` (a gap), until the items before it arrive or
      `reset/2` moves `local` past the gap (after `updates.getDifference`).

  Pure: the engine (`Telixir.Client.Updates`) keeps one per sequence. `pending` is a map keyed by
  where each item starts, so the next item is found in constant time; it's normally empty or
  holds a few items for half a second.
  """

  @enforce_keys [:local]
  defstruct [:local, pending: %{}]

  @typedoc "A sequence whose items carry `payload`."
  @type t(payload) :: %__MODULE__{
          local: integer(),
          pending: %{integer() => {integer(), payload}}
        }

  @type t :: t(term())

  @doc """
  A sequence at `local`.

  ## Examples

      iex> Telixir.Client.Updates.Box.new(10).local
      10

  """
  @spec new(integer()) :: %__MODULE__{local: integer(), pending: %{}}
  def new(local) when is_integer(local), do: %__MODULE__{local: local}

  @doc """
  Pushes an item; returns the items that now apply, oldest first, and the new box.

  ## Examples

      iex> alias Telixir.Client.Updates.Box
      iex> {[], box} = Box.push(Box.new(10), 12, 1, :b)
      iex> Box.gap?(box)
      true
      iex> {[:a, :b], box} = Box.push(box, 11, 1, :a)
      iex> {box.local, Box.gap?(box)}
      {12, false}
      iex> Box.push(box, 12, 1, :b_again)
      {[], box}

  """
  @spec push(t(payload), integer(), non_neg_integer(), payload) :: {[payload], t(payload)}
        when payload: term()
  def push(%__MODULE__{local: local} = box, number, count, payload) do
    start = number - count

    cond do
      start == local -> drain(%{box | local: number}, [payload])
      start < local -> {[], box}
      true -> {[], %{box | pending: Map.put_new(box.pending, start, {number, payload})}}
    end
  end

  @doc """
  Moves the sequence to `local` (from `updates.getDifference` or `updates.getState`): pending
  items it already covers are dropped, and those that now follow it apply.
  """
  @spec reset(t(payload), integer()) :: {[payload], t(payload)} when payload: term()
  def reset(%__MODULE__{} = box, local) when is_integer(local),
    do: drain(%{box | local: local}, [])

  @doc """
  The pending items, oldest first: what's left when a gap can't be filled.

  ## Examples

      iex> alias Telixir.Client.Updates.Box
      iex> {[], box} = Box.push(Box.new(10), 14, 1, :d)
      iex> {[], box} = Box.push(box, 12, 1, :b)
      iex> Box.flush(box)
      [:b, :d]

  """
  @spec flush(t(payload)) :: [payload] when payload: term()
  def flush(%__MODULE__{pending: pending}) do
    pending
    |> Enum.sort_by(fn {start, _item} -> start end)
    |> Enum.map(fn {_start, {_number, payload}} -> payload end)
  end

  @doc "Whether items are waiting for a gap to fill."
  @spec gap?(t()) :: boolean()
  def gap?(%__MODULE__{pending: pending}), do: map_size(pending) > 0

  defp drain(%__MODULE__{local: local, pending: pending} = box, applied) do
    case Map.pop(pending, local) do
      {{number, payload}, rest} ->
        drain(%{box | local: number, pending: rest}, [payload | applied])

      {nil, _pending} ->
        {:lists.reverse(applied), drop_covered(box)}
    end
  end

  # Items starting before `local` can never apply any more.
  defp drop_covered(%__MODULE__{pending: pending} = box) when map_size(pending) == 0, do: box

  defp drop_covered(%__MODULE__{local: local, pending: pending} = box),
    do: %{box | pending: Map.filter(pending, fn {start, _item} -> start > local end)}
end
