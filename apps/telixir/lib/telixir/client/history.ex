defmodule Telixir.Client.History do
  @moduledoc """
  A chat's messages as a lazy stream, newest first, of its history or of a search in it
  (`Telixir.stream_messages/3`). Runs in the caller's process. By id: `Telixir.Client.History.ById`.

  The stream asks for pages of 100 (`messages.getHistory` or `messages.search`), each from the
  oldest message of the page before (`offset_id`), until a page comes back empty, the answer is
  complete (`messages.messages`, not a slice), the offset stops moving, or the `:limit` is
  reached. A short page isn't the end: Telegram can give fewer than asked mid-history. Nothing is asked until the stream is read; a failed page raises
  `Telixir.Error` there, as streams do. Flood waits are handled per page, as for any request
  (`Telixir.Client.Requests`), and the users and chats of each page go to the peer cache.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @page 100
  # Message ids are 32-bit: a bigger one would be sent truncated.
  @max_id 2_147_483_647
  @options [
    limit: :infinity,
    offset_id: 0,
    min_id: 0,
    max_id: 0,
    search: nil,
    timeout: 30_000
  ]

  @doc "See `Telixir.stream_messages/3`."
  @spec stream_messages(term(), Telixir.Peer.t(), keyword()) :: Enumerable.t()
  def stream_messages(client, peer, opts) do
    opts = Keyword.validate!(opts, @options)
    _checked = for option <- opts, do: check!(option)
    Stream.resource(fn -> start(client, peer, opts) end, &next_page/1, fn _state -> :ok end)
  end

  # Values are shown: none of these options holds a secret.
  defp check!({:limit, limit}) when limit == :infinity or (is_integer(limit) and limit >= 0),
    do: :ok

  defp check!({key, id})
       when key in [:offset_id, :min_id, :max_id] and is_integer(id) and id in 0..@max_id,
       do: :ok

  defp check!({:search, search}) when is_nil(search) or (is_binary(search) and search != ""),
    do: :ok

  defp check!({:timeout, t}) when t == :infinity or (is_integer(t) and t > 0), do: :ok

  defp check!({name, value}),
    do: raise(ArgumentError, "#{name}: not a valid value, got: #{inspect(value)}")

  defp start(client, peer, opts) do
    case Resolver.resolve(client, peer, opts[:timeout]) do
      {:ok, {input, _chat_id}} ->
        %{
          client: client,
          input: input,
          self_id: Client.self_id(client),
          offset_id: opts[:offset_id],
          left: opts[:limit],
          opts: opts,
          done?: false
        }

      {:error, error} ->
        raise error
    end
  end

  defp next_page(%{done?: true} = state), do: {:halt, state}
  defp next_page(%{left: 0} = state), do: {:halt, state}

  defp next_page(state) do
    limit = if state.left == :infinity, do: @page, else: min(@page, state.left)
    request = page_request(state, limit)

    case Requests.invoke(state.client, request, timeout: state.opts[:timeout]) do
      {:ok, %{messages: []}} ->
        {:halt, state}

      {:ok, %{messages: raw} = result} ->
        page(state, result, raw)

      {:ok, %{_: name}} ->
        raise Telixir.Error.new(:protocol, "#{name}: no messages in the answer")

      {:error, error} ->
        raise error
    end
  end

  defp page_request(%{opts: opts} = state, limit), do: page_request(state, limit, opts[:search])

  defp page_request(%{opts: opts} = state, limit, nil) do
    %{
      _: :"messages.getHistory",
      peer: state.input,
      offset_id: state.offset_id,
      offset_date: 0,
      add_offset: 0,
      limit: limit,
      max_id: opts[:max_id],
      min_id: opts[:min_id],
      hash: 0
    }
  end

  defp page_request(%{opts: opts} = state, limit, query) do
    %{
      _: :"messages.search",
      peer: state.input,
      q: query,
      filter: %{_: :inputMessagesFilterEmpty},
      min_date: 0,
      max_date: 0,
      offset_id: state.offset_id,
      add_offset: 0,
      limit: limit,
      max_id: opts[:max_id],
      min_id: opts[:min_id],
      hash: 0
    }
  end

  defp built(%{messages: raw} = result, state) do
    entities = Telixir.Message.index_entities(%{users: result.users, chats: result.chats})

    for message <- raw,
        built = Telixir.Message.from_tl(message, entities, state.client, state.self_id),
        built != nil,
        do: built
  end

  # The :limit counts messages given (messageEmpty isn't one). The end: a complete answer, or
  # an offset that didn't move (the server didn't page).
  defp page(state, result, raw) do
    messages = built(result, state)
    given = if state.left == :infinity, do: messages, else: :lists.sublist(messages, state.left)
    %{id: oldest} = :lists.last(raw)
    left = if state.left == :infinity, do: :infinity, else: state.left - length(given)
    stuck? = state.offset_id > 0 and oldest >= state.offset_id
    complete? = match?(%{_: :"messages.messages"}, result)
    {given, %{state | offset_id: oldest, left: left, done?: complete? or stuck?}}
  end
end
