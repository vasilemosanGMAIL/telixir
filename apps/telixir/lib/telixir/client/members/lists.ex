defmodule Telixir.Client.Members.Lists do
  @moduledoc """
  Members as Telegram lists them: a page of a supergroup's or channel's
  (`from_page/3`), or a basic group's, which comes whole from `messages.getFullChat`
  (`basic_group/3`), so `Telixir.stream_members/3` filters and searches it here (`wanted?/2`),
  where Telegram does it for supergroups.
  """

  alias Telixir.Client.Requests

  @doc """
  The members of basic group `chat_id` (as TL has it), as `Telixir.Member`s. Stores the users
  that came with them in the peer cache.
  """
  @spec basic_group(term(), integer(), timeout()) ::
          {:ok, [Telixir.Member.t()]} | {:error, Telixir.Error.t()}
  def basic_group(client, chat_id, timeout) do
    request = %{_: :"messages.getFullChat", chat_id: chat_id}

    with {:ok, %{full_chat: %{participants: participants}} = result} <-
           Requests.invoke(client, request, timeout: timeout) do
      users = users(client, result)
      id = Telixir.Peer.id(:chat, chat_id)
      raw = Map.get(participants, :participants) || own(participants)
      {:ok, Enum.map(raw, &Telixir.Member.from_tl(&1, id, users))}
    end
  end

  @doc """
  The members in `result` (a `channels.channelParticipants` or `channels.channelParticipant`)
  of chat `id`, Bot API style. Stores their users in the peer cache.
  """
  @spec from_page(term(), map(), integer()) :: [Telixir.Member.t()]
  def from_page(client, %{participants: raw} = result, id) do
    users = users(client, result)
    Enum.map(raw, &Telixir.Member.from_tl(&1, id, users))
  end

  def from_page(client, %{participant: participant} = result, id),
    do: [Telixir.Member.from_tl(participant, id, users(client, result))]

  # chatParticipantsForbidden: only this account's own place, if that.
  defp own(%{self_participant: %{} = participant}), do: [participant]
  defp own(_forbidden), do: []

  @doc """
  The users of a result (`users`) as `Telixir.User`s by id, stored in the peer cache first.
  """
  @spec users(term(), map()) :: %{integer() => Telixir.User.t()}
  def users(client, result) do
    _stored = Requests.remember(client, result)
    Map.new(result.users, &{&1.id, Telixir.User.from_tl(&1)})
  end

  @doc "Whether `member` passes the `:filter` and `:search` of `opts`."
  @spec wanted?(Telixir.Member.t(), keyword()) :: boolean()
  def wanted?(member, opts), do: kind?(member, opts[:filter]) and named?(member, opts[:search])

  defp kind?(_member, :all), do: true
  defp kind?(%Telixir.Member{status: status}, :admins), do: status in [:creator, :admin]
  defp kind?(%Telixir.Member{user: %Telixir.User{bot?: bot?}}, :bots), do: bot?
  # Basic groups have no banned or restricted members.
  defp kind?(_member, _filter), do: false

  defp named?(_member, nil), do: true

  defp named?(%Telixir.Member{user: %Telixir.User{} = user}, search) do
    names = Enum.reject([user.first_name, user.last_name, user.username], &is_nil/1)

    names
    |> Enum.join(" ")
    |> String.downcase()
    |> String.contains?(String.downcase(search))
  end

  defp named?(_member, _search), do: false
end
