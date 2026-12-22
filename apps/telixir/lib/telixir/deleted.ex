defmodule Telixir.Deleted do
  @moduledoc """
  Messages deleted in one chat, as `c:Telixir.Handler.handle_delete/2` gets them.

    * `chat_id` - the chat (`Telixir.Peer` id), or `nil` when it isn't known. Telegram says which
      chat only for channels and supergroups; for private chats and basic groups it sends
      the message ids alone, and the handler finds the chat among the messages it has seen
      recently (its `:recent_messages` option). Ids it hasn't seen come with `chat_id: nil`.
    * `message_ids` - the deleted messages' ids
    * `client` - the client it came from

  Telegram doesn't always tell: a deletion may never arrive, or arrive late.
  """

  @enforce_keys [:message_ids]
  defstruct [:chat_id, :client, message_ids: []]

  @type t :: %__MODULE__{chat_id: integer() | nil, message_ids: [integer()], client: term()}
end
