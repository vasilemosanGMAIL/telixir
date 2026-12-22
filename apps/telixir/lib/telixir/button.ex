defmodule Telixir.Button do
  @moduledoc """
  A button under a message: an inline button (under the message, often from a bot) or a
  reply-keyboard button (shown instead of the keyboard). `Telixir.Message.buttons` lists them by
  row; press one with `Telixir.click/3`.

  To send buttons, build them with `callback/2`, `url/2`, `copy/2` (inline) or `text/1`,
  `request_phone/1`, `request_location/1` (reply keyboard), and pass their rows as the
  `:buttons` option of `Telixir.send_message/4`, `Telixir.edit_message/3` and the media senders:

      Telixir.send_message(:bot, chat, "Which type?",
        buttons: [
          [Telixir.Button.callback("House", "type:house"), Telixir.Button.callback("Flat", "type:flat")],
          [Telixir.Button.url("All listings", "https://example.com/listings")]
        ]
      )

  A pressed callback button reaches the bot as a `Telixir.Callback`
  (`c:Telixir.Handler.handle_callback/2`).

    * `text` - the label
    * `type` - what pressing does:
      * inline: `:callback` (asks the bot; `data` holds its payload), `:url`, `:login_url`,
        `:web_app`, `:switch_inline`, `:copy`, `:user`, `:game`, `:buy`, `:disabled`
      * reply keyboard: `:text` (sends its label as a message), `:request_phone`,
        `:request_location`, `:request_poll`, `:request_peer`, `:web_app`
    * `inline?` - an inline button, or a reply-keyboard one
    * `row`, `column` - its place, from 0
    * `data` - a `:callback` button's payload (bytes)
    * `url` - for `:url`, `:login_url` and `:web_app`
    * `value` - what else the type carries: the text of `:copy`, the query of
      `:switch_inline`, the user id of `:user`
  """

  @enforce_keys [:text, :type, :row, :column]
  defstruct [:text, :type, :row, :column, :data, :url, :value, inline?: true]

  @type type ::
          :callback
          | :url
          | :login_url
          | :web_app
          | :switch_inline
          | :copy
          | :user
          | :game
          | :buy
          | :disabled
          | :text
          | :request_phone
          | :request_location
          | :request_poll
          | :request_peer
          | :unknown

  @type t :: %__MODULE__{
          text: String.t(),
          type: type(),
          row: non_neg_integer(),
          column: non_neg_integer(),
          data: binary() | nil,
          url: String.t() | nil,
          value: term(),
          inline?: boolean()
        }

  @doc """
  An inline button that sends `data` (1 to 64 bytes, Telegram's limit) to the bot when
  pressed. `row` and `column` are set by where the button is sent.

  ## Examples

      iex> Telixir.Button.callback("House", "type:house").data
      "type:house"

  """
  @spec callback(String.t(), binary()) :: t()
  def callback(text, data) when is_binary(data) and byte_size(data) in 1..64,
    do: new(text, :callback, true, data: data)

  def callback(_text, data) when is_binary(data),
    do: raise(ArgumentError, "callback data is 1 to 64 bytes, got #{byte_size(data)}")

  def callback(_text, data),
    do: raise(ArgumentError, "callback data is a string, got: #{inspect(data)}")

  @doc "An inline button that opens `url`."
  @spec url(String.t(), String.t()) :: t()
  def url(text, url) when is_binary(url), do: new(text, :url, true, url: url)

  @doc "An inline button that copies `copy_text` to the clipboard of whoever presses it."
  @spec copy(String.t(), String.t()) :: t()
  def copy(text, copy_text) when is_binary(copy_text),
    do: new(text, :copy, true, value: copy_text)

  @doc "A reply-keyboard button: pressing it sends `text` as a message."
  @spec text(String.t()) :: t()
  def text(text), do: new(text, :text, false, [])

  @doc "A reply-keyboard button that asks to share the user's phone number."
  @spec request_phone(String.t()) :: t()
  def request_phone(text), do: new(text, :request_phone, false, [])

  @doc "A reply-keyboard button that asks to share the user's location."
  @spec request_location(String.t()) :: t()
  def request_location(text), do: new(text, :request_location, false, [])

  defp new(text, type, inline?, fields) when is_binary(text) do
    button = %__MODULE__{text: text, type: type, row: 0, column: 0, inline?: inline?}
    struct!(button, fields)
  end

  @doc """
  The rows of buttons of a TL `ReplyMarkup` (`[]` for none, or a keyboard being hidden).

  ## Examples

      iex> markup = %{_: :replyInlineMarkup, rows: [%{_: :keyboardInlineButtonRow, buttons: [
      ...>   %{_: :keyboardInlineButton, text: "House",
      ...>     type: %{_: :inlineButtonTypeCallback, data: "template:house"}}]}]}
      iex> [[button]] = Telixir.Button.rows(markup)
      iex> {button.text, button.type, button.data}
      {"House", :callback, "template:house"}

  """
  @spec rows(map() | nil) :: [[t()]]
  def rows(%{_: :replyInlineMarkup, rows: rows}), do: buttons(rows, true)
  def rows(%{_: :replyKeyboardMarkup, rows: rows}), do: buttons(rows, false)
  def rows(_none), do: []

  @doc """
  The button of `rows` named by `target`: its label, `{row, column}` (from 0), or a
  `Telixir.Button` (returned as it is).

  ## Examples

      iex> rows = [[%Telixir.Button{text: "Yes", type: :text, row: 0, column: 0}]]
      iex> {Telixir.Button.find(rows, "Yes").column, Telixir.Button.find(rows, {0, 0}).text}
      {0, "Yes"}
      iex> Telixir.Button.find(rows, "No")
      nil

  """
  @spec find([[t()]], String.t() | {non_neg_integer(), non_neg_integer()} | t()) :: t() | nil
  def find(_rows, %__MODULE__{} = button), do: button

  def find(rows, {row, column})
      when is_integer(row) and is_integer(column) and row >= 0 and column >= 0 do
    buttons = Enum.at(rows, row, [])
    Enum.at(buttons, column)
  end

  def find(_rows, {_row, _column}), do: nil

  def find(rows, text) when is_binary(text) do
    all = List.flatten(rows)
    Enum.find(all, &(&1.text == text))
  end

  @doc "The labels of `rows`, in order."
  @spec labels([[t()]]) :: [String.t()]
  def labels(rows), do: for(row <- rows, button <- row, do: button.text)

  defp buttons(rows, inline?) do
    for {%{buttons: buttons}, row} <- Enum.with_index(rows) do
      for {button, column} <- Enum.with_index(buttons) do
        base = %__MODULE__{text: button.text, type: :unknown, row: row, column: column}
        typed(%{base | inline?: inline?}, button.type)
      end
    end
  end

  defp typed(button, %{_: :inlineButtonTypeCallback, data: data}),
    do: %{button | type: :callback, data: data}

  defp typed(button, %{_: :inlineButtonTypeUrl, url: url}), do: %{button | type: :url, url: url}

  defp typed(button, %{_: name, url: url}) when name in [:inlineButtonTypeUrlAuth],
    do: %{button | type: :login_url, url: url}

  defp typed(button, %{_: name, url: url})
       when name in [:inlineButtonTypeWebView, :buttonTypeSimpleWebView],
       do: %{button | type: :web_app, url: url}

  defp typed(button, %{_: :inlineButtonTypeSwitchInline, query: query}),
    do: %{button | type: :switch_inline, value: query}

  defp typed(button, %{_: :inlineButtonTypeCopy, copy_text: text}),
    do: %{button | type: :copy, value: text}

  defp typed(button, %{_: :inlineButtonTypeUserProfile, user_id: id}),
    do: %{button | type: :user, value: id}

  defp typed(button, %{_: name}), do: %{button | type: Map.get(simple(), name, :unknown)}

  defp simple do
    %{
      inlineButtonTypeGame: :game,
      inlineButtonTypeBuy: :buy,
      inlineButtonTypeDisabled: :disabled,
      buttonTypeDefault: :text,
      buttonTypeRequestPhone: :request_phone,
      buttonTypeRequestGeoLocation: :request_location,
      buttonTypeRequestPoll: :request_poll,
      buttonTypeRequestPeer: :request_peer
    }
  end
end
