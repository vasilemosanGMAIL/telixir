defmodule Telixir.Dialog do
  @moduledoc """
  A chat in the account's chat list (`Telixir.stream_dialogs/2`): a private chat, group or channel,
  with its latest message.

    * `chat_id` - the chat's Bot API style id (`Telixir.Peer`)
    * `chat` - the `Telixir.User` or `Telixir.Chat`
    * `message` - its latest message, a `Telixir.Message` (`nil` if Telegram left it out)
    * `unread_count`, `unread_mentions_count`
    * `pinned?` - pinned at the top of the list
    * `archived?` - in the archive
    * `raw` - the TL `dialog`; left out of `inspect/1`
  """

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:chat_id]
  defstruct [
    :chat_id,
    :chat,
    :message,
    unread_count: 0,
    unread_mentions_count: 0,
    pinned?: false,
    archived?: false,
    raw: nil
  ]

  @type t :: %__MODULE__{
          chat_id: integer(),
          chat: Telixir.User.t() | Telixir.Chat.t() | nil,
          message: Telixir.Message.t() | nil,
          unread_count: non_neg_integer(),
          unread_mentions_count: non_neg_integer(),
          pinned?: boolean(),
          archived?: boolean(),
          raw: map() | nil
        }

  @doc """
  The dialog of a TL `dialog`, with its chat and latest message (`messages` keyed by
  `{chat_id, id}`, `chats` by chat id).

  ## Examples

      iex> raw = %{_: :dialog, peer: %{_: :peerUser, user_id: 7}, top_message: 3,
      ...>   unread_count: 2, unread_mentions_count: 0, pinned: true, folder_id: nil}
      iex> dialog = Telixir.Dialog.from_tl(raw, %{}, %{})
      iex> {dialog.chat_id, dialog.unread_count, dialog.pinned?, dialog.archived?}
      {7, 2, true, false}

  """
  @spec from_tl(
          map(),
          %{{integer(), integer()} => Telixir.Message.t()},
          %{integer() => term()}
        ) ::
          t()
  def from_tl(%{_: :dialog, peer: peer} = dialog, messages, chats) do
    chat_id = Telixir.Peer.from_tl(peer)

    %__MODULE__{
      chat_id: chat_id,
      chat: Map.get(chats, chat_id),
      message: Map.get(messages, {chat_id, dialog.top_message}),
      unread_count: dialog.unread_count,
      unread_mentions_count: dialog.unread_mentions_count,
      pinned?: Map.get(dialog, :pinned) == true,
      archived?: Map.get(dialog, :folder_id) == 1,
      raw: dialog
    }
  end
end
