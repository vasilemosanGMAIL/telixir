defmodule Telixir.Client.Updates.Held do
  @moduledoc """
  The updates `Telixir.Client.Updates` holds while a difference request runs, in arrival order, to
  apply once it's done.

  The queue is capped by weight: each item counts 1, plus its updates, users and chats (an
  `updates` batch carries those lists), up to 10,000 by default. A count of items alone would
  let one account hold 10,000 batches of hundreds of KB each. An account in many busy chats can
  get thousands of updates during one slow request; past the cap, what was held is dropped and
  replaced by one `:lost`, which makes the engine fetch the common difference when it applies
  it. The
  dropped updates of the account come back with that difference; a channel's come back with
  its own difference, which the next update of the channel starts by showing a gap. So the
  engine's memory stays bounded, and nothing is lost for good.
  """

  @max 10_000

  @typedoc "An update to apply, or `:lost` (fetch the difference)."
  @type item :: {:object, map()} | :lost

  @typedoc "The held items, with their total weight (`:queue.len/1` walks the whole queue)."
  @type t :: {non_neg_integer(), :queue.queue(item())}

  @doc "Nothing held."
  @spec new() :: t()
  def new, do: {0, :queue.new()}

  @doc """
  Holds `item` after the others; past a total weight of `max`, they're all replaced by one
  `:lost`.

      iex> held = Telixir.Client.Updates.Held.new()
      iex> held = Telixir.Client.Updates.Held.push(held, {:object, %{n: 1}}, 2)
      iex> held = Telixir.Client.Updates.Held.push(held, {:object, %{n: 2}}, 2)
      iex> full = Telixir.Client.Updates.Held.push(held, {:object, %{n: 3}}, 2)
      iex> {item, _rest} = Telixir.Client.Updates.Held.pop(full)
      iex> item
      :lost
  """
  @spec push(t(), item(), pos_integer()) :: t()
  def push(held, item, max \\ @max)

  def push({weight, queue}, item, max) do
    case weight + weight(item) do
      more when more <= max -> {more, :queue.in(item, queue)}
      _over -> {1, :queue.from_list([:lost])}
    end
  end

  @doc "The oldest item and the rest, or `:empty`."
  @spec pop(t()) :: {item(), t()} | :empty
  def pop({count, queue}) do
    case :queue.out(queue) do
      {{:value, item}, rest} -> {item, {count - weight(item), rest}}
      {:empty, _queue} -> :empty
    end
  end

  # An item's share of memory, roughly: its lists are short, so length/1 is cheap.
  defp weight({:object, object}),
    do: 1 + size_of(object, :updates) + size_of(object, :users) + size_of(object, :chats)

  defp weight(:lost), do: 1

  defp size_of(object, key) do
    case object do
      %{^key => list} when is_list(list) -> length(list)
      _none -> 0
    end
  end
end
