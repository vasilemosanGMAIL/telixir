defmodule Telixir.Client.Keyboard do
  @moduledoc """
  The TL `ReplyMarkup` for the `:buttons` and `:keyboard` options of sending and editing:
  rows of inline buttons, rows of reply-keyboard buttons, `:remove` (hides the reply
  keyboard) or `:force_reply`. A bad value raises `ArgumentError`, before anything is sent.
  """

  @keyboard_options [:resize, :one_time, :persistent, :placeholder, :selective]

  @doc """
  The markup for `buttons` with the reply-keyboard options `keyboard`, or `nil` for no
  `buttons`.

  ## Examples

      iex> markup = Telixir.Client.Keyboard.markup([[Telixir.Button.callback("Yes", "y")]], [])
      iex> [%{buttons: [button]}] = markup.rows
      iex> {markup._, button.type}
      {:replyInlineMarkup, %{_: :inlineButtonTypeCallback, data: "y"}}

      iex> Telixir.Client.Keyboard.markup(:remove, [])
      %{_: :replyKeyboardHide, selective: false}

  """
  @spec markup([[Telixir.Button.t()]] | :remove | :force_reply | nil, keyword()) :: map() | nil
  def markup(nil, []), do: nil

  def markup(nil, _keyboard),
    do: raise(ArgumentError, ":keyboard needs reply-keyboard :buttons, :remove or :force_reply")

  def markup(:remove, keyboard) do
    opts = options!(keyboard, [:selective])
    %{_: :replyKeyboardHide, selective: opts[:selective] || false}
  end

  def markup(:force_reply, keyboard) do
    opts = options!(keyboard, [:one_time, :placeholder, :selective])
    base = %{_: :replyKeyboardForceReply, single_use: opts[:one_time] || false}
    with_common(base, opts)
  end

  def markup(rows, keyboard) when is_list(rows) do
    unless Enum.all?(rows, &row?/1),
      do: raise(ArgumentError, ":buttons takes rows: a list of lists of Telixir.Button structs")

    case kinds(rows) do
      [] -> %{_: :replyInlineMarkup, rows: []}
      [true] -> inline(rows, keyboard)
      [false] -> reply(rows, keyboard)
      _both -> raise ArgumentError, "inline and reply-keyboard buttons can't be mixed"
    end
  end

  def markup(other, _keyboard) do
    raise ArgumentError,
          "invalid :buttons: expected rows of Telixir.Button, :remove or :force_reply, got " <>
            inspect(other)
  end

  defp row?(row), do: is_list(row) and Enum.all?(row, &is_struct(&1, Telixir.Button))

  defp kinds(rows) do
    all = List.flatten(rows)
    kinds = Enum.map(all, & &1.inline?)
    Enum.uniq(kinds)
  end

  defp inline(rows, []) do
    encoded =
      for row <- rows, do: %{_: :keyboardInlineButtonRow, buttons: Enum.map(row, &button/1)}

    %{_: :replyInlineMarkup, rows: encoded}
  end

  defp inline(_rows, _keyboard),
    do: raise(ArgumentError, ":keyboard is for reply-keyboard buttons, not inline ones")

  defp reply(rows, keyboard) do
    opts = options!(keyboard, @keyboard_options)
    encoded = for row <- rows, do: %{_: :keyboardButtonRow, buttons: Enum.map(row, &button/1)}

    base = %{
      _: :replyKeyboardMarkup,
      rows: encoded,
      resize: Keyword.get(opts, :resize, true),
      single_use: opts[:one_time] || false,
      persistent: opts[:persistent] || false
    }

    with_common(base, opts)
  end

  defp with_common(markup, opts) do
    selective = Map.put(markup, :selective, opts[:selective] || false)

    case opts[:placeholder] do
      nil -> selective
      text when is_binary(text) -> Map.put(selective, :placeholder, text)
    end
  end

  defp options!(keyboard, allowed) do
    opts = Keyword.validate!(keyboard, allowed)
    Enum.each(opts, &option!/1)
    opts
  end

  defp option!({:placeholder, text}) when is_binary(text), do: :ok
  defp option!({_flag, value}) when is_boolean(value), do: :ok

  defp option!({key, _value}),
    do: raise(ArgumentError, "invalid #{inspect(key)} in :keyboard: #{expected(key)}")

  defp expected(:placeholder), do: "expected a string"
  defp expected(_flag), do: "expected a boolean"

  defp button(%Telixir.Button{inline?: true, text: text} = button),
    do: %{_: :keyboardInlineButton, text: text, type: inline_type(button)}

  defp button(%Telixir.Button{text: text} = button),
    do: %{_: :keyboardButton, text: text, type: reply_type(button)}

  defp inline_type(%{type: :callback, data: data}) when is_binary(data),
    do: %{_: :inlineButtonTypeCallback, data: data}

  defp inline_type(%{type: :url, url: url}) when is_binary(url),
    do: %{_: :inlineButtonTypeUrl, url: url}

  defp inline_type(%{type: :copy, value: text}) when is_binary(text),
    do: %{_: :inlineButtonTypeCopy, copy_text: text}

  defp inline_type(button), do: unsupported(button)

  defp reply_type(%{type: :text}), do: %{_: :buttonTypeDefault}
  defp reply_type(%{type: :request_phone}), do: %{_: :buttonTypeRequestPhone}
  defp reply_type(%{type: :request_location}), do: %{_: :buttonTypeRequestGeoLocation}
  defp reply_type(button), do: unsupported(button)

  @spec unsupported(Telixir.Button.t()) :: no_return()
  defp unsupported(%{type: type}) do
    raise ArgumentError,
          "a #{inspect(type)} button can't be sent; build buttons with Telixir.Button.callback/2, " <>
            "url/2, copy/2, text/1, request_phone/1 or request_location/1"
  end
end
