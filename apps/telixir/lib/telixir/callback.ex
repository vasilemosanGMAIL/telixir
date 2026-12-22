defmodule Telixir.Callback do
  @moduledoc ~S"""
  A press of an inline callback button (`Telixir.Button.callback/2`) under one of the bot's
  messages, as `c:Telixir.Handler.handle_callback/2` gets it:

      def handle_callback(%Telixir.Callback{data: "type:" <> type} = callback, state) do
        Telixir.answer(callback, "Saved")
        Telixir.edit_message(callback, "Type: #{type}", buttons: [])
      end

  Answer every press with `Telixir.answer/3` (the app shows a spinner until then), within about
  15 seconds. `Telixir.edit_message/3` edits the message whose button was pressed,
  `Telixir.callback_message/2` fetches it, `Telixir.reply/3` sends to its chat, and the callback names
  that chat wherever a `Telixir.Peer` goes (`Telixir.send_message(bot, callback, ...)`).

    * `id` - the query id that `Telixir.answer/3` answers
    * `chat_id` - the chat of the message (Bot API style, see `Telixir.Peer`)
    * `message_id` - the message whose button was pressed
    * `sender_id`, `sender` - who pressed it, and the `Telixir.User` when the update included it
    * `data` - the button's data (bytes)
    * `chat_instance` - the same for every press in one chat, across the bot's messages
    * `game` - the game's short name, for a game button (`data` is `nil` then)
    * `client` - the client it came to
    * `raw` - the TL `updateBotCallbackQuery`; left out of `inspect/1`
  """

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:id, :chat_id, :message_id, :sender_id]
  defstruct [
    :id,
    :chat_id,
    :message_id,
    :sender_id,
    :sender,
    :data,
    :chat_instance,
    :game,
    :client,
    raw: nil
  ]

  @type t :: %__MODULE__{
          id: integer(),
          chat_id: integer(),
          message_id: integer(),
          sender_id: integer(),
          sender: Telixir.User.t() | nil,
          data: binary() | nil,
          chat_instance: integer() | nil,
          game: String.t() | nil,
          client: term(),
          raw: map() | nil
        }

  @doc """
  Builds a callback from a TL `updateBotCallbackQuery` and the users it came with, for
  `client`.

  ## Examples

      iex> update = %{_: :updateBotCallbackQuery, query_id: 99, user_id: 7,
      ...>   peer: %{_: :peerUser, user_id: 7}, msg_id: 12, chat_instance: 5, data: "y"}
      iex> callback = Telixir.Callback.from_tl(update, %{users: []}, :bot)
      iex> {callback.id, callback.chat_id, callback.message_id, callback.data}
      {99, 7, 12, "y"}

  """
  @spec from_tl(map(), map(), term()) :: t()
  def from_tl(%{_: :updateBotCallbackQuery, user_id: user_id} = update, entities, client) do
    users = Map.get(entities, :users, [])
    sender = Enum.find(users, &match?(%{_: :user, id: ^user_id}, &1))

    %__MODULE__{
      id: update.query_id,
      chat_id: Telixir.Peer.from_tl(update.peer),
      message_id: update.msg_id,
      sender_id: user_id,
      sender: sender && Telixir.User.from_tl(sender),
      data: Map.get(update, :data),
      chat_instance: Map.get(update, :chat_instance),
      game: Map.get(update, :game_short_name),
      client: client,
      raw: update
    }
  end
end
