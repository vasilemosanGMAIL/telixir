defmodule Telixir.Client.Members.Listing do
  @moduledoc """
  A group's or channel's members as a lazy stream, in the caller's process:
  `Telixir.stream_members/3`.

  A supergroup or channel pages through `channels.getParticipants` (200 at a time, filtered
  and searched by Telegram) until a short page, the filter's `count`, or the `:limit`.
  Nothing is asked until the stream is read. A basic group's list comes whole
  (`Telixir.Client.Members.Lists`).
  """

  alias Telixir.Client.Members.Lists
  alias Telixir.Client.Members.Target
  alias Telixir.Client.Requests

  @default_timeout 30_000
  @page 200
  @filters [:all, :admins, :bots, :banned, :restricted]
  @options [filter: :all, search: nil, limit: :infinity, timeout: @default_timeout]

  @doc "See `Telixir.stream_members/3`."
  @spec stream(term(), Telixir.Peer.t(), keyword()) :: Enumerable.t()
  def stream(client, peer, opts) do
    opts = Keyword.validate!(opts, @options)
    _checked = for option <- opts, do: check!(option, opts)
    Stream.resource(fn -> start(client, peer, opts) end, &next_page/1, fn _state -> :ok end)
  end

  # Values are shown: none of these options holds a secret.
  defp check!({:filter, filter}, _opts) when filter in @filters, do: :ok
  defp check!({:search, nil}, _opts), do: :ok

  defp check!({:search, search}, opts) when is_binary(search) do
    if opts[:filter] in [:all, :banned, :restricted],
      do: :ok,
      else: raise(ArgumentError, "search: works with filter: :all, :banned or :restricted")
  end

  defp check!({:limit, limit}, _opts)
       when limit == :infinity or (is_integer(limit) and limit >= 0),
       do: :ok

  defp check!({:timeout, t}, _opts) when t == :infinity or (is_integer(t) and t > 0), do: :ok

  defp check!({name, value}, _opts),
    do: raise(ArgumentError, "#{name}: not a valid value, got: #{inspect(value)}")

  defp start(client, peer, opts) do
    case Target.chat(client, peer, Requests.deadline(opts[:timeout])) do
      {:ok, chat} -> %{client: client, chat: chat, offset: 0, left: opts[:limit], opts: opts}
      {:error, error} -> raise error
    end
  end

  defp next_page(%{left: 0} = state), do: {:halt, state}
  defp next_page(%{chat: :done} = state), do: {:halt, state}

  defp next_page(%{chat: {:chat, chat_id, _id}} = state) do
    members = raise_error(Lists.basic_group(state.client, chat_id, state.opts[:timeout]))
    wanted = Enum.filter(members, &Lists.wanted?(&1, state.opts))
    given = take(wanted, state.left)
    {given, %{state | chat: :done, left: left(state.left, given)}}
  end

  defp next_page(%{chat: {:channel, input, _id}} = state) do
    request = %{
      _: :"channels.getParticipants",
      channel: input,
      filter: filter(state.opts[:filter], state.opts[:search]),
      offset: state.offset,
      limit: @page,
      hash: 0
    }

    case Requests.invoke(state.client, request, timeout: state.opts[:timeout]) do
      {:ok, %{_: :"channels.channelParticipants", participants: []}} -> {:halt, state}
      {:ok, %{_: :"channels.channelParticipants"} = result} -> page(state, result)
      {:ok, %{_: name}} -> raise Telixir.Error.new(:protocol, "#{name}: no members in the answer")
      {:error, error} -> raise error
    end
  end

  defp page(%{chat: {:channel, _input, id}} = state, %{participants: raw} = result) do
    members = Lists.from_page(state.client, result, id)
    given = take(members, state.left)
    offset = state.offset + length(raw)
    next = %{state | offset: offset, left: left(state.left, given)}
    done? = length(raw) < @page or offset >= result.count
    {given, if(done?, do: %{next | chat: :done}, else: next)}
  end

  defp filter(:all, nil), do: %{_: :channelParticipantsRecent}
  defp filter(:all, search), do: %{_: :channelParticipantsSearch, q: search}
  defp filter(:admins, _search), do: %{_: :channelParticipantsAdmins}
  defp filter(:bots, _search), do: %{_: :channelParticipantsBots}
  defp filter(:banned, search), do: %{_: :channelParticipantsKicked, q: search || ""}
  defp filter(:restricted, search), do: %{_: :channelParticipantsBanned, q: search || ""}

  defp take(members, :infinity), do: members
  defp take(members, left), do: Enum.take(members, left)

  defp left(:infinity, _given), do: :infinity
  defp left(left, given), do: left - length(given)

  defp raise_error({:ok, value}), do: value
  defp raise_error({:error, error}), do: raise(error)
end
