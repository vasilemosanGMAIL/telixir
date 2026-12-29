defmodule Telixir.Test.Fake.Deliveries do
  @moduledoc false

  # What users send in a Telixir.Test.Fake: each message is composed, then released (at once, or
  # by the test, with `hold: true`).

  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.Telegram
  alias Telixir.Test.Fake.View

  @options [:reply_to, :chat, :caption, hold: false]

  @doc "See `Telixir.Test.Fake.deliver/4`."
  @spec deliver(View.fake(), term(), Telegram.content(), keyword()) :: Telixir.Message.t()
  def deliver(fake, from, content, opts) do
    opts = validate!(opts)
    given = [caption: opts[:caption]] ++ target(fake, opts)

    [message] =
      send(fake, from, opts[:hold], fn state, user ->
        {raw, next} = Telegram.compose(state, user, content, given)
        {[raw], next}
      end)

    message
  end

  @doc "See `Telixir.Test.Fake.deliver_album/4`."
  @spec album(View.fake(), term(), [term()], keyword()) :: [Telixir.Message.t()]
  def album(fake, from, items, opts) do
    opts = validate!(opts)
    items = items!(items, opts[:caption])
    given = target(fake, opts)
    send(fake, from, opts[:hold], &Telegram.compose_album(&1, &2, items, given))
  end

  @doc "See `Telixir.Test.Fake.release/2`."
  @spec release(View.fake(), [Telixir.Message.t()]) :: :ok
  def release(fake, messages) do
    ids = for message <- messages, do: held_id!(fake, message)

    Server.update(fake.server, fn state ->
      {updates, next} = release_all(state, ids)
      {:ok, updates, next}
    end)
  end

  defp send(fake, from, hold?, compose) do
    {raws, state} =
      Server.update(fake.server, fn state ->
        {user, known} = Telegram.user(state, View.key(from))
        {raws, composed} = compose.(known, user)
        ids = if hold?, do: [], else: Enum.map(raws, & &1.id)
        {updates, next} = release_all(composed, ids)
        {{raws, next}, updates, next}
      end)

    for raw <- raws, do: View.message(fake, state, raw)
  end

  defp release_all(state, ids), do: Enum.map_reduce(ids, state, &Telegram.release(&2, &1))

  defp held_id!(%{client: client}, %Telixir.Message{client: client, id: id}), do: id

  defp held_id!(_fake, %Telixir.Message{id: id}),
    do: raise(ArgumentError, "Telixir.Test.Fake.release/2: message #{id} belongs to another fake")

  defp validate!(opts) do
    opts = Keyword.validate!(opts, @options)

    unless is_boolean(opts[:hold]),
      do: raise(ArgumentError, "hold must be true or false, got: #{inspect(opts[:hold])}")

    opts
  end

  defp target(fake, opts) do
    chat_id = opts[:chat] && View.chat_id(fake, opts[:chat])
    [reply_to: message_id(opts[:reply_to]), chat_id: chat_id]
  end

  defp message_id(nil), do: nil
  defp message_id(%Telixir.Message{id: id}), do: id
  defp message_id(id) when is_integer(id), do: id

  # As Telegram has it: 2 to 10 files, and photos and documents don't mix.
  defp items!(items, caption) do
    count = length(items)

    unless count in 2..10,
      do: raise(ArgumentError, "an album has 2 to 10 files, got #{count}")

    [{first, own} | rest] = parsed = Enum.map(items, &item!/1)
    kinds = for {content, _caption} <- parsed, uniq: true, do: kind(content)

    if length(kinds) > 1,
      do: raise(ArgumentError, "Telegram doesn't mix photos and documents in one album")

    [{first, own || caption} | rest]
  end

  defp item!(:photo), do: {:photo, nil}
  defp item!({:document, name}) when is_binary(name), do: {{:document, name}, nil}

  defp item!({:photo, opts}) when is_list(opts), do: {:photo, own_caption(opts)}

  defp item!({{:document, name}, opts}) when is_binary(name) and is_list(opts),
    do: {{:document, name}, own_caption(opts)}

  defp item!(other) do
    raise ArgumentError,
          "an album item is :photo or {:document, file_name}, or either with its caption, " <>
            "{:photo, caption: text}, got: #{inspect(other)}"
  end

  defp own_caption(opts), do: Keyword.validate!(opts, [:caption])[:caption]

  defp kind(:photo), do: :photo
  defp kind({:document, _name}), do: :document
end
