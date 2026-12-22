defmodule Telixir.Client.Dialogs do
  @moduledoc """
  The account's chat list as a lazy stream, most recent first (`Telixir.stream_dialogs/2`). Runs in
  the caller's process.

  Pages of 100 (`messages.getDialogs`), each from the last dialog of the page before: its
  latest message's date and id, and its peer (`offset_date`, `offset_id`, `offset_peer`,
  worked out by `Telixir.Client.Dialogs.Page`). Pinned dialogs come first, and are left out of the
  pages after (`exclude_pinned`); each chat is given once anyway. `folder_id` 0 is the main
  list, 1 the archive; left out, both. The stream ends with a complete answer, a short page, an
  offset that doesn't move, or the `:limit`. Nothing is asked until the stream is read; a failed page raises
  `Telixir.Error` there.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Dialogs.Page
  alias Telixir.Client.Requests

  @page 100
  @options [limit: :infinity, archived: false, timeout: 30_000]

  @doc "See `Telixir.stream_dialogs/2`."
  @spec stream(term(), keyword()) :: Enumerable.t()
  def stream(client, opts) do
    opts = Keyword.validate!(opts, @options)
    _checked = for option <- opts, do: check!(option)
    Stream.resource(fn -> start(client, opts) end, &next_page/1, fn _state -> :ok end)
  end

  # Values are shown: none of these options holds a secret.
  defp check!({:limit, limit}) when limit == :infinity or (is_integer(limit) and limit >= 0),
    do: :ok

  defp check!({:archived, archived}) when is_boolean(archived) or archived == :all, do: :ok
  defp check!({:timeout, t}) when t == :infinity or (is_integer(t) and t > 0), do: :ok

  defp check!({name, value}),
    do: raise(ArgumentError, "#{name}: not a valid value, got: #{inspect(value)}")

  defp start(client, opts) do
    %{
      client: client,
      self_id: Client.self_id(client),
      offset: {0, 0, %{_: :inputPeerEmpty}},
      left: opts[:limit],
      seen: MapSet.new(),
      opts: opts,
      done?: false
    }
  end

  defp next_page(%{done?: true} = state), do: {:halt, state}
  defp next_page(%{left: 0} = state), do: {:halt, state}

  # Always a full page, trimmed to the :limit here: a small one (1, say) could otherwise be
  # only the archive's folder entry, with nothing to go on from.
  defp next_page(state) do
    limit = @page

    case Requests.invoke(state.client, request(state, limit), timeout: state.opts[:timeout]) do
      {:ok, %{dialogs: []}} -> {:halt, state}
      {:ok, %{dialogs: _dialogs} = result} -> page(state, result, limit)
      {:ok, %{_: name}} -> raise Telixir.Error.new(:protocol, "#{name}: no dialogs in the answer")
      {:error, error} -> raise error
    end
  end

  defp request(state, limit) do
    {date, id, peer} = state.offset

    %{
      _: :"messages.getDialogs",
      offset_date: date,
      offset_id: id,
      offset_peer: peer,
      limit: limit,
      hash: 0,
      folder_id: folder(state.opts[:archived]),
      exclude_pinned: id != 0
    }
  end

  defp folder(false), do: 0
  defp folder(true), do: 1
  defp folder(:all), do: nil

  defp page(state, result, limit) do
    {dialogs, seen} = Page.dialogs(result, state.seen, state.client, state.self_id)
    given = if state.left == :infinity, do: dialogs, else: Enum.take(dialogs, state.left)
    {given, advance(%{state | seen: seen}, result, given, limit)}
  end

  # The end: a complete answer (messages.dialogs), a short page, or no offset to go on from, or
  # one that doesn't move. A page with nothing new (the archive folder alone, say) isn't. The
  # page grew `seen` already: past what :limit gives, the stream ends anyway.
  defp advance(state, %{dialogs: raw} = result, given, limit) do
    left = if state.left == :infinity, do: :infinity, else: state.left - length(given)
    offset = Page.next_offset(result)
    complete? = match?(%{_: :"messages.dialogs"}, result) or length(raw) < limit
    done? = complete? or offset in [nil, state.offset]
    %{state | left: left, offset: offset || state.offset, done?: done?}
  end
end
