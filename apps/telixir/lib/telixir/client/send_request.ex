defmodule Telixir.Client.SendRequest do
  @moduledoc """
  Builds the `messages.sendMessage` request for `Telixir.send_message/4` from its options, with a
  random id picked once. A bad option value raises `ArgumentError`: it's a programming error.
  """

  alias Telixir.Client.Keyboard

  @options [:reply_to, :silent, :schedule, :link_preview, :entities, :parse_mode, :timeout] ++
             [:buttons, :keyboard]

  @doc "Checks that `opts` holds only options `Telixir.send_message/4` takes; raises otherwise."
  @spec validate!(keyword()) :: keyword()
  def validate!(opts), do: Keyword.validate!(opts, @options)

  @doc """
  The request for `text` to the `InputPeer` `input`, with `opts` applied.

  ## Examples

      iex> request = Telixir.Client.SendRequest.new(%{_: :inputPeerSelf}, "hi", silent: true)
      iex> {request.message, request.silent, is_integer(request.random_id)}
      {"hi", true, true}

  """
  @spec new(map(), String.t(), keyword()) :: map()
  def new(input, text, opts) do
    base = %{_: :"messages.sendMessage", peer: input, message: text, random_id: random_id()}
    {with_markup, rest} = put_markup(base, opts)
    Enum.reduce(rest, with_markup, &put_option/2)
  end

  @doc """
  The `messages.sendMedia` request for `media` (an `InputMedia`) with `caption`, to `input`,
  with `opts` applied (`:reply_to`, `:silent`, `:schedule`, `:entities`, `:buttons`,
  `:keyboard`).
  """
  @spec media(map(), map(), String.t(), keyword()) :: map()
  def media(input, media, caption, opts) do
    base = %{
      _: :"messages.sendMedia",
      peer: input,
      media: media,
      message: caption,
      random_id: random_id()
    }

    {with_markup, rest} = put_markup(base, opts)
    Enum.reduce(rest, with_markup, &put_option/2)
  end

  @doc """
  `request` with the `reply_markup` of the `:buttons` and `:keyboard` options
  (`Telixir.Client.Keyboard`), and the options left.
  """
  @spec put_markup(map(), keyword()) :: {map(), keyword()}
  def put_markup(request, opts) do
    {buttons, without_buttons} = Keyword.pop(opts, :buttons)
    {keyboard, rest} = Keyword.pop(without_buttons, :keyboard, [])

    case Keyboard.markup(buttons, keyboard) do
      nil -> {request, rest}
      markup -> {Map.put(request, :reply_markup, markup), rest}
    end
  end

  @doc """
  The `messages.editMessage` request for message `id` in `input`: the new `text` (`nil`
  keeps it) and its TL `entities`, with `:buttons` and `:link_preview` from `opts`.
  """
  @spec edit(map(), integer(), {String.t() | nil, [map()]}, keyword()) :: map()
  def edit(input, id, {text, entities}, opts) do
    if is_nil(text) and not Keyword.has_key?(opts, :buttons),
      do: raise(ArgumentError, "Telixir.edit_message/3: give a text, :buttons or both")

    base = %{_: :"messages.editMessage", peer: input, id: id}
    with_text = if text, do: Map.put(base, :message, text), else: base

    with_entities =
      if entities == [], do: with_text, else: Map.put(with_text, :entities, entities)

    {with_markup, _rest} = put_markup(with_entities, Keyword.take(opts, [:buttons]))
    :ok = inline_only!(with_markup)

    case opts[:link_preview] do
      false -> Map.put(with_markup, :no_webpage, true)
      _shown -> with_markup
    end
  end

  # Telegram edits inline buttons only: a reply keyboard belongs to the chat, not a message.
  defp inline_only!(%{reply_markup: %{_: :replyInlineMarkup}}), do: :ok

  defp inline_only!(%{reply_markup: _keyboard}),
    do: raise(ArgumentError, "Telixir.edit_message/3 takes inline buttons only (or [] for none)")

  defp inline_only!(_none), do: :ok

  @doc """
  The `messages.sendMultiMedia` request for an album of `media` (`InputMedia`s) to `input`:
  each item gets its own random id, the first one the caption and its entities.
  """
  @spec album(map(), [map()], {String.t(), [map()]}, keyword()) :: map()
  def album(input, [first | rest], {caption, entities}, opts) do
    head = single(first, caption, entities)
    singles = [head | Enum.map(rest, &single(&1, "", []))]
    base = %{_: :"messages.sendMultiMedia", peer: input, multi_media: singles}
    Enum.reduce(opts, base, &put_option/2)
  end

  defp single(media, caption, entities) do
    item = %{_: :inputSingleMedia, media: media, random_id: random_id(), message: caption}
    if entities == [], do: item, else: Map.put(item, :entities, entities)
  end

  @doc """
  `opts` with the TL `entities` the text was formatted into (`Telixir.Client.InputText`) in place
  of `:entities` and `:parse_mode`.
  """
  @spec with_entities(keyword(), [map()]) :: keyword()
  def with_entities(opts, entities) do
    opts = Keyword.drop(opts, [:entities, :parse_mode])
    if entities == [], do: opts, else: Keyword.put(opts, :entities, entities)
  end

  @doc """
  `request` with `schedule_date` set from a `{:schedule, DateTime}` option; unchanged for
  `nil`. Raises `ArgumentError` for anything else.
  """
  @spec schedule(map(), {:schedule, DateTime.t() | nil}) :: map()
  def schedule(request, {:schedule, nil}), do: request

  def schedule(request, {:schedule, %DateTime{} = at}),
    do: Map.put(request, :schedule_date, DateTime.to_unix(at))

  def schedule(_request, {:schedule, other}),
    do: raise(ArgumentError, "schedule: expects a DateTime, got: #{inspect(other)}")

  @doc "The `messageReplyHeader` matching a request's `reply_to`, or `nil`."
  @spec reply_header(map()) :: map() | nil
  def reply_header(%{reply_to: %{reply_to_msg_id: id}}),
    do: %{_: :messageReplyHeader, reply_to_msg_id: id}

  def reply_header(_request), do: nil

  defp put_option({:reply_to, %Telixir.Message{id: id}}, request),
    do: put_option({:reply_to, id}, request)

  defp put_option({:reply_to, id}, request) when is_integer(id),
    do: Map.put(request, :reply_to, %{_: :inputReplyToMessage, reply_to_msg_id: id})

  defp put_option({:silent, silent?}, request) when is_boolean(silent?),
    do: Map.put(request, :silent, silent?)

  defp put_option({:schedule, %DateTime{}} = option, request), do: schedule(request, option)

  defp put_option({:link_preview, preview?}, request) when is_boolean(preview?),
    do: Map.put(request, :no_webpage, not preview?)

  defp put_option({:entities, entities}, request) when is_list(entities),
    do: Map.put(request, :entities, entities)

  defp put_option({key, nil}, request) when key in [:reply_to, :schedule], do: request
  defp put_option({:timeout, _timeout}, request), do: request

  defp put_option({key, _value}, _request) do
    raise ArgumentError, "invalid #{inspect(key)} for send_message: #{expected(key)}"
  end

  defp expected(:reply_to), do: "expected a message id, a Telixir.Message or nil"
  defp expected(:schedule), do: "expected a DateTime or nil"
  defp expected(:entities), do: "expected a list of TL MessageEntity maps"
  defp expected(_boolean), do: "expected a boolean"

  defp random_id do
    <<id::signed-64>> = :crypto.strong_rand_bytes(8)
    id
  end
end
