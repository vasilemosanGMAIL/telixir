defmodule Telixir.Test.Fake.Channels do
  @moduledoc """
  The supergroups of `Telixir.Test.Fake`: made up by title, each with its own `pts`, as Telegram
  numbers a channel's updates apart from the account's.

  Their messages take ids from 1 000 000 up, apart from the private chats' and basic groups',
  so the fake keeps all messages in one map.
  """

  alias Telixir.Test.Fake.Objects

  @first_channel_id 700
  @first_message_id 1_000_000
  @channel_offset 1_000_000_000_000

  @typedoc "A supergroup as the fake keeps it: `id` is TL's (positive)."
  @type channel :: %{id: pos_integer(), title: String.t(), access_hash: integer(), pts: integer()}

  @typedoc "Supergroups by id and by title, and the next ids to give."
  @type t :: %{
          channels: %{pos_integer() => channel()},
          titles: %{String.t() => pos_integer()},
          next_channel: pos_integer(),
          next_message: pos_integer()
        }

  @doc """
  No supergroups yet: the next get ids from `first_channel`, their messages from
  `first_message`.
  """
  @spec new(pos_integer(), pos_integer()) :: t()
  def new(first_channel \\ @first_channel_id, first_message \\ @first_message_id),
    do: %{channels: %{}, titles: %{}, next_channel: first_channel, next_message: first_message}

  @doc "Whether `chat_id` (Bot API style) is a supergroup's."
  @spec chat?(integer()) :: boolean()
  def chat?(chat_id), do: chat_id < -@channel_offset

  @doc "The TL id of supergroup chat `chat_id` (Bot API style)."
  @spec tl_id(integer()) :: pos_integer()
  def tl_id(chat_id) when is_integer(chat_id), do: -chat_id - @channel_offset

  @doc """
  The supergroup titled `title` (made up the first time, with an id from 700), or the one of Bot API chat id `chat_id`. Raises `ArgumentError` for an
  unknown id.
  """
  @spec supergroup(map(), String.t() | integer()) :: {channel(), map()}
  def supergroup(%{channels: channels} = state, title) when is_binary(title) do
    case Map.fetch(channels.titles, String.downcase(title)) do
      {:ok, id} -> {Map.fetch!(channels.channels, id), state}
      :error -> new_supergroup(state, title)
    end
  end

  def supergroup(%{channels: channels} = state, chat_id) when is_integer(chat_id) do
    case Map.fetch(channels.channels, tl_id(chat_id)) do
      {:ok, channel} ->
        {channel, state}

      :error ->
        raise ArgumentError, "Telixir.Test.Fake knows no supergroup #{chat_id}: name one by title"
    end
  end

  defp new_supergroup(%{channels: channels} = state, title) do
    id = channels.next_channel
    channel = %{id: id, title: title, access_hash: id * 11, pts: 0}

    next = %{
      channels
      | channels: Map.put(channels.channels, id, channel),
        titles: Map.put(channels.titles, String.downcase(title), id),
        next_channel: id + 1
    }

    {channel, %{state | channels: next}}
  end

  @doc "The Bot API chat id of supergroup `channel_id` (TL's)."
  @spec chat_id(pos_integer()) :: integer()
  def chat_id(channel_id) when is_integer(channel_id), do: -channel_id - @channel_offset

  @doc "Whether supergroup `channel_id` (TL's) exists."
  @spec known?(map(), integer()) :: boolean()
  def known?(%{channels: channels}, channel_id), do: Map.has_key?(channels.channels, channel_id)

  @doc "The TL `channel` of supergroup `channel_id` (TL's)."
  @spec tl_channel(map(), pos_integer()) :: map()
  def tl_channel(%{channels: channels}, channel_id) do
    channels.channels
    |> Map.fetch!(channel_id)
    |> Objects.channel()
  end

  @doc "A new message id in a supergroup."
  @spec next_message_id(map()) :: {pos_integer(), map()}
  def next_message_id(%{channels: channels} = state) do
    id = channels.next_message + 1
    {id, %{state | channels: %{channels | next_message: id}}}
  end

  @doc """
  The update for `message` in supergroup chat `chat_id`, of `kind` (`:new` or `:edit`),
  moving the supergroup's `pts` by one.
  """
  @spec message_update(map(), :new | :edit, map(), integer()) :: {map(), map()}
  def message_update(state, kind, message, chat_id) do
    {pts, next} = bump(state, tl_id(chat_id), 1)
    name = if kind == :new, do: :updateNewChannelMessage, else: :updateEditChannelMessage
    {%{_: name, message: message, pts: pts, pts_count: 1}, next}
  end

  @doc "The update that pins or unpins message `id` in supergroup chat `chat_id`."
  @spec pin_update(map(), integer(), integer(), boolean()) :: {map(), map()}
  def pin_update(state, chat_id, id, pinned?) do
    channel_id = tl_id(chat_id)
    {pts, next} = bump(state, channel_id, 1)

    update = %{
      _: :updatePinnedChannelMessages,
      pinned: pinned?,
      channel_id: channel_id,
      messages: [id],
      pts: pts,
      pts_count: 1
    }

    {update, next}
  end

  @doc """
  `channels.deleteMessages`: the answer, `messages.affectedMessages` at the supergroup's new
  `pts`, and the state.
  """
  @spec delete(map(), integer(), [integer()]) :: {map(), map()}
  def delete(state, channel_id, ids) do
    count = length(ids)
    {pts, next} = bump(state, channel_id, count)
    {Objects.affected(pts, count), next}
  end

  defp bump(%{channels: channels} = state, channel_id, count) do
    channel = Map.fetch!(channels.channels, channel_id)
    pts = channel.pts + count
    moved = Map.put(channels.channels, channel_id, %{channel | pts: pts})
    {pts, %{state | channels: %{channels | channels: moved}}}
  end
end
