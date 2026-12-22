defmodule Telixir.Client.Handler.Recent do
  @moduledoc """
  The chats of a handler's recent messages in private chats and basic groups, whose
  deletions don't say where they were (their message ids are unique per account). A map for
  lookups and a `:queue` for age, at most `limit` ids: the oldest is forgotten first.
  """

  @enforce_keys [:limit]
  defstruct [:limit, :order, chats: %{}, size: 0]

  @type t :: %__MODULE__{
          limit: non_neg_integer(),
          chats: %{integer() => integer()},
          order: :queue.queue(integer()),
          size: non_neg_integer()
        }

  @doc "An empty memory of at most `limit` messages."
  @spec new(non_neg_integer()) :: t()
  def new(limit), do: %__MODULE__{limit: limit, order: :queue.new()}

  @doc "Remembers that message `id` is in chat `chat_id`; nothing when the limit is 0."
  @spec put(t(), integer(), integer()) :: t()
  def put(%__MODULE__{limit: 0} = recent, _id, _chat_id), do: recent

  def put(%__MODULE__{} = recent, id, chat_id) do
    chats = Map.put(recent.chats, id, chat_id)
    order = :queue.in(id, recent.order)

    if recent.size >= recent.limit do
      {{:value, oldest}, rest} = :queue.out(order)
      %{recent | chats: Map.delete(chats, oldest), order: rest}
    else
      %{recent | chats: chats, order: order, size: recent.size + 1}
    end
  end

  @doc "The chat of message `id`, or `:global` when it isn't remembered."
  @spec chat(t(), integer()) :: integer() | :global
  def chat(%__MODULE__{chats: chats}, id), do: Map.get(chats, id, :global)

  @doc "`ids` grouped by their chat (`:global` for those not remembered)."
  @spec group(t(), [integer()]) :: %{(integer() | :global) => [integer()]}
  def group(%__MODULE__{} = recent, ids), do: Enum.group_by(ids, &chat(recent, &1))

  @doc "Forgets messages `ids` (they were deleted)."
  @spec forget(t(), [integer()]) :: t()
  def forget(%__MODULE__{} = recent, ids), do: %{recent | chats: Map.drop(recent.chats, ids)}
end
