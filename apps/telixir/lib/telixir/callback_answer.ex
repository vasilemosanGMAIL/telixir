defmodule Telixir.CallbackAnswer do
  @moduledoc """
  What a bot answered when an inline button was pressed (`Telixir.click/3`).

    * `text` - a notification to show, or `nil`; `alert?` means a dialog rather than a toast
    * `url` - a link to open (a `:url` button's, or one the bot sent back), or `nil`

  Bots usually answer by sending or editing messages too: those arrive as updates (in a
  `Telixir.Handler`, or a `Telixir.conversation/4` with `Telixir.Conversation.get_response/2` and
  `Telixir.Conversation.get_edit/2`).
  """

  defstruct [:text, :url, alert?: false]

  @type t :: %__MODULE__{text: String.t() | nil, url: String.t() | nil, alert?: boolean()}
end
