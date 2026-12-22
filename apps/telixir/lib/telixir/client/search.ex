defmodule Telixir.Client.Search do
  @moduledoc """
  Messages that match a text across all the account's chats, newest first, as a lazy stream
  (`Telixir.search_messages/3`, `messages.searchGlobal`). Runs in the caller's process, like
  `Telixir.Client.History`: pages of 100 are asked as the stream is read, each from where the last
  ended (`next_rate`, and the last message's chat and id), until a page is empty or complete,
  or the `:limit` is reached. For user accounts: Telegram refuses it to bots.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Requests
  alias Telixir.Client.Search.Page

  @page 100
  @options [limit: :infinity, chats: :all, timeout: 30_000]

  @doc "See `Telixir.search_messages/3`."
  @spec stream(term(), String.t(), keyword()) :: Enumerable.t()
  def stream(client, query, opts) do
    opts = Keyword.validate!(opts, @options)
    check!(query, opts)
    Stream.resource(fn -> start(client, query, opts) end, &next_page/1, fn _state -> :ok end)
  end

  defp check!(query, opts) do
    unless is_binary(query) and query != "",
      do: raise(ArgumentError, "a search needs some text, got: #{inspect(query)}")

    limit = opts[:limit]

    unless limit == :infinity or (is_integer(limit) and limit >= 0),
      do: raise(ArgumentError, "limit: not a valid value, got: #{inspect(limit)}")

    unless opts[:chats] in [:all, :users, :groups, :channels],
      do: raise(ArgumentError, "chats: expected :all, :users, :groups or :channels")
  end

  defp start(client, query, opts) do
    %{
      client: client,
      query: query,
      self_id: Client.self_id(client),
      rate: 0,
      offset_peer: %{_: :inputPeerEmpty},
      offset_id: 0,
      left: opts[:limit],
      opts: opts,
      done?: false
    }
  end

  defp next_page(%{done?: true} = state), do: {:halt, state}
  defp next_page(%{left: 0} = state), do: {:halt, state}

  defp next_page(state) do
    limit = if state.left == :infinity, do: @page, else: min(@page, state.left)

    case Requests.invoke(state.client, request(state, limit), timeout: state.opts[:timeout]) do
      {:ok, %{messages: []}} ->
        {:halt, state}

      {:ok, %{messages: raw} = result} ->
        Page.next(state, Requests.remember(state.client, result), raw)

      {:ok, _other} ->
        raise Telixir.Error.new(:protocol, "messages.searchGlobal: no messages in the answer")

      {:error, error} ->
        raise error
    end
  end

  defp request(state, limit) do
    base = %{
      _: :"messages.searchGlobal",
      q: state.query,
      filter: %{_: :inputMessagesFilterEmpty},
      min_date: 0,
      max_date: 0,
      offset_rate: state.rate,
      offset_peer: state.offset_peer,
      offset_id: state.offset_id,
      limit: limit
    }

    Map.merge(base, only(state.opts[:chats]))
  end

  defp only(:all), do: %{}
  defp only(:users), do: %{users_only: true}
  defp only(:groups), do: %{groups_only: true}
  defp only(:channels), do: %{broadcasts_only: true}
end
