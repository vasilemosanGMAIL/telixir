defmodule Telixir.Client.SentMessage do
  @moduledoc """
  The `Telixir.Message` that `messages.sendMessage` or `messages.sendMedia` created, from either
  shape of Telegram's answer: `updateShortSentMessage` (private chats and basic groups: the
  new id and date only, the rest is what was sent) or `updates` (channels, Saved Messages,
  media and the rest: the whole message, found by the random id sent).
  """

  alias Telixir.Client.Client
  alias Telixir.Client.SendRequest

  @new_message [:updateNewMessage, :updateNewChannelMessage, :updateNewScheduledMessage]
  @edit_message [:updateEditMessage, :updateEditChannelMessage]

  @doc "The message `request` created in chat `chat_id`, from Telegram's `answer`."
  @spec from_answer(term(), map(), map(), integer()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def from_answer(client, %{_: :updateShortSentMessage} = short, request, chat_id) do
    self_id = own_id(client)

    message = %{
      _: :message,
      id: short.id,
      peer_id: Telixir.Peer.to_tl(chat_id),
      from_id: if(self_id, do: %{_: :peerUser, user_id: self_id}),
      flags: [:out],
      message: request.message,
      date: short.date,
      entities: short.entities || request[:entities],
      media: short.media,
      reply_to: SendRequest.reply_header(request),
      reply_markup: request[:reply_markup]
    }

    {:ok, Telixir.Message.from_tl(message, %{}, client)}
  end

  # In Saved Messages Telegram sets `out: false`; the account's id makes it outgoing.
  def from_answer(client, %{updates: updates} = answer, request, _chat_id) do
    with id when is_integer(id) <- message_id(updates, request.random_id),
         %{} = message <- new_message(updates, id) do
      {:ok, Telixir.Message.from_tl(message, answer, client, own_id(client))}
    else
      nil ->
        {:error, Telixir.Error.new(:protocol, "the answer to #{request._} had no message")}
    end
  end

  def from_answer(_client, %{_: name}, %{_: method}, _chat_id),
    do: {:error, Telixir.Error.new(:protocol, "#{method} returned #{name}")}

  @doc "The message `id` as `messages.editMessage` left it, from Telegram's `updates` answer."
  @spec from_edit_answer(term(), map(), integer()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def from_edit_answer(client, %{updates: updates} = answer, id) do
    found =
      Enum.find_value(updates, fn
        %{_: name, message: %{id: ^id} = message} when name in @edit_message -> message
        _other -> nil
      end)

    case found do
      nil ->
        {:error,
         Telixir.Error.new(:protocol, "the answer to messages.editMessage had no message")}

      message ->
        {:ok, Telixir.Message.from_tl(message, answer, client, own_id(client))}
    end
  end

  def from_edit_answer(_client, %{_: name}, _id),
    do: {:error, Telixir.Error.new(:protocol, "messages.editMessage returned #{name}")}

  @doc """
  The messages an album request (`messages.sendMultiMedia`) created, in the order sent,
  found in Telegram's `updates` answer by each item's random id.
  """
  @spec all_from_answer(term(), map(), map()) ::
          {:ok, [Telixir.Message.t()]} | {:error, Telixir.Error.t()}
  def all_from_answer(client, answer, %{multi_media: items} = request) do
    random_ids = for %{random_id: random_id} <- items, do: random_id
    all_by_random_ids(client, answer, random_ids, request._)
  end

  @doc """
  The messages a request with these random ids created (an album), in their order, found in
  Telegram's `updates` answer; an error if one is missing. `method` names the request in
  errors.
  """
  @spec all_by_random_ids(term(), map(), [integer()], atom()) ::
          {:ok, [Telixir.Message.t()]} | {:error, Telixir.Error.t()}
  def all_by_random_ids(client, answer, random_ids, method) do
    case by_random_ids(client, answer, random_ids, method) do
      {:ok, messages} -> all(messages, method)
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Like `all_by_random_ids/4`, with `nil` for each message the answer doesn't have: Telegram
  forwards what it can, and skips messages it can't (deleted ones, service messages).
  """
  @spec by_random_ids(term(), map(), [integer()], atom()) ::
          {:ok, [Telixir.Message.t() | nil]} | {:error, Telixir.Error.t()}
  def by_random_ids(client, %{updates: updates} = answer, random_ids, _method) do
    self_id = own_id(client)

    ids =
      for %{_: :updateMessageID, random_id: random_id, id: id} <- updates,
          into: %{},
          do: {random_id, id}

    created =
      for %{_: name, message: %{id: id} = message} <- updates,
          name in @new_message,
          into: %{},
          do: {id, message}

    entities = Telixir.Message.index_entities(answer)

    messages =
      for random_id <- random_ids do
        message = Map.get(created, Map.get(ids, random_id))
        message && Telixir.Message.from_tl(message, entities, client, self_id)
      end

    {:ok, messages}
  end

  def by_random_ids(_client, %{_: name}, _random_ids, method),
    do: {:error, Telixir.Error.new(:protocol, "#{method} returned #{name}")}

  defp all(messages, method) do
    if nil in messages,
      do: {:error, Telixir.Error.new(:protocol, "the answer to #{method} missed some messages")},
      else: {:ok, messages}
  end

  defp message_id(updates, random_id) do
    Enum.find_value(updates, fn
      %{_: :updateMessageID, random_id: ^random_id, id: id} -> id
      _other -> nil
    end)
  end

  defp new_message(updates, id) do
    Enum.find_value(updates, fn
      %{_: name, message: %{id: ^id} = message} when name in @new_message -> message
      _other -> nil
    end)
  end

  defp own_id(client) do
    case Client.user_id(client) do
      id when is_integer(id) -> id
      _unknown -> nil
    end
  end
end
