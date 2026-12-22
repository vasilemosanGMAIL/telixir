defmodule Telixir.Client.Members.Lookup do
  @moduledoc """
  One member of a group or channel, in the caller's process: `Telixir.get_member/4`
  (`channels.getParticipant`, or a basic group's whole list).
  """

  alias Telixir.Client.Members.Lists
  alias Telixir.Client.Members.Target
  alias Telixir.Client.Requests

  @default_timeout 30_000

  @doc "See `Telixir.get_member/4`."
  @spec get(term(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Member.t()} | {:error, Telixir.Error.t()}
  def get(client, chat_peer, user_peer, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, chat, user} <- Target.both(client, chat_peer, user_peer, deadline) do
      fetch(client, chat, user, deadline)
    end
  end

  defp fetch(client, {:channel, input, id}, {peer, _input_user, _user_id}, deadline) do
    request = %{_: :"channels.getParticipant", channel: input, participant: peer}

    with {:ok, %{participant: _participant} = result} <-
           Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      [member] = Lists.from_page(client, result, id)
      {:ok, member}
    end
  end

  defp fetch(client, {:chat, chat_id, _id}, {_peer, _input_user, user_id}, deadline) do
    with {:ok, members} <- Lists.basic_group(client, chat_id, Requests.left(deadline)) do
      case Enum.find(members, &(&1.user_id == user_id)) do
        nil -> {:error, Telixir.Error.from_rpc(400, "USER_NOT_PARTICIPANT")}
        member -> {:ok, member}
      end
    end
  end
end
