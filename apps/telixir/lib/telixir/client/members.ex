defmodule Telixir.Client.Members do
  @moduledoc """
  Banning, restricting and promoting members of a group or channel, in the caller's process:
  `Telixir.ban/4`, `Telixir.unban/4`, `Telixir.kick/4`, `Telixir.restrict/5`, `Telixir.promote/5`. Listing them is
  `Telixir.Client.Members.Listing`.

  Supergroups and channels use `channels.editBanned` and `channels.editAdmin`. Basic groups
  have only creators, admins and members: they remove with `messages.deleteChatUser` and make
  admins with `messages.editChatAdmin`; restrictions, timed bans and ranks need a supergroup
  (`:supergroup_required`).
  """

  alias Telixir.Client.Members.Target
  alias Telixir.Client.Requests

  @default_timeout 30_000

  @doc "See `Telixir.ban/4`."
  @spec ban(term(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def ban(client, chat_peer, user_peer, opts) do
    opts = Keyword.validate!(opts, until: nil, timeout: @default_timeout)
    until = until!(opts[:until])

    act(client, chat_peer, user_peer, opts, fn
      {:channel, input, _id}, {peer, _input_user, _user_id} ->
        {:ok, edit_banned(input, peer, %{view_messages: true, until_date: until})}

      {:chat, _chat_id, _id}, _user when until != 0 ->
        supergroup_required("a ban with until:")

      {:chat, chat_id, _id}, {_peer, input_user, _user_id} ->
        {:ok, %{_: :"messages.deleteChatUser", chat_id: chat_id, user_id: input_user}}
    end)
  end

  @doc "See `Telixir.unban/4`."
  @spec unban(term(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def unban(client, chat_peer, user_peer, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)

    act(client, chat_peer, user_peer, opts, fn
      {:channel, input, _id}, {peer, _input_user, _user_id} ->
        {:ok, edit_banned(input, peer, %{until_date: 0})}

      # A basic group keeps no ban list: someone removed may simply be added again.
      {:chat, _chat_id, _id}, _user ->
        :none
    end)
  end

  @doc "See `Telixir.kick/4`."
  @spec kick(term(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def kick(client, chat_peer, user_peer, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, chat, user} <- Target.both(client, chat_peer, user_peer, deadline) do
      kick_from(client, chat, user, deadline)
    end
  end

  # A supergroup or channel can only ban: a kick is a ban lifted at once, so they may come back.
  defp kick_from(client, {:channel, input, _id}, {peer, _input_user, _user_id}, deadline) do
    ban = edit_banned(input, peer, %{view_messages: true, until_date: 0})

    with :ok <- send_request(client, ban, deadline) do
      send_request(client, edit_banned(input, peer, %{until_date: 0}), deadline)
    end
  end

  defp kick_from(client, {:chat, chat_id, _id}, {_peer, input_user, _user_id}, deadline) do
    request = %{_: :"messages.deleteChatUser", chat_id: chat_id, user_id: input_user}
    send_request(client, request, deadline)
  end

  @doc "See `Telixir.restrict/5`."
  @spec restrict(term(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def restrict(client, chat_peer, user_peer, restrictions, opts) do
    opts = Keyword.validate!(opts, until: nil, timeout: @default_timeout)
    allowed = Telixir.Member.restrictions()
    names = names!(restrictions, allowed, "restrictions", "Telixir.Member.restrictions/0")
    until = until!(opts[:until])
    rights = Map.new(names, &{&1, true})

    act(client, chat_peer, user_peer, opts, fn
      {:channel, input, _id}, {peer, _input_user, _user_id} ->
        {:ok, edit_banned(input, peer, Map.put(rights, :until_date, until))}

      {:chat, _chat_id, _id}, _user ->
        supergroup_required("restricting a member")
    end)
  end

  @doc "See `Telixir.promote/5`."
  @spec promote(term(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def promote(client, chat_peer, user_peer, rights, opts) do
    opts = Keyword.validate!(opts, rank: nil, timeout: @default_timeout)

    names =
      names!(rights, Telixir.Member.admin_rights(), "rights", "Telixir.Member.admin_rights/0")

    rank = rank!(opts[:rank])

    act(client, chat_peer, user_peer, opts, fn
      {:channel, input, _id}, {_peer, input_user, _user_id} ->
        {:ok, edit_admin(input, input_user, names, rank)}

      {:chat, _chat_id, _id}, _user when rank != nil ->
        supergroup_required("an admin's rank")

      {:chat, chat_id, _id}, {_peer, input_user, _user_id} ->
        admin? = names != []

        {:ok,
         %{_: :"messages.editChatAdmin", chat_id: chat_id, user_id: input_user, is_admin: admin?}}
    end)
  end

  # Resolves the chat and the user, builds the request, and sends it.
  defp act(client, chat_peer, user_peer, opts, build) do
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, chat, user} <- Target.both(client, chat_peer, user_peer, deadline) do
      case build.(chat, user) do
        {:ok, request} -> send_request(client, request, deadline)
        :none -> :ok
        {:error, _error} = error -> error
      end
    end
  end

  defp edit_banned(input, peer, rights) do
    %{
      _: :"channels.editBanned",
      channel: input,
      participant: peer,
      banned_rights: Map.put(rights, :_, :chatBannedRights)
    }
  end

  defp edit_admin(input, input_user, names, rank) do
    rights = Map.new(names, &{&1, true})

    %{
      _: :"channels.editAdmin",
      channel: input,
      user_id: input_user,
      admin_rights: Map.put(rights, :_, :chatAdminRights),
      rank: rank
    }
  end

  defp send_request(client, request, deadline) do
    case Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      {:ok, _result} -> :ok
      {:error, _error} = error -> error
    end
  end

  defp supergroup_required(what),
    do: {:error, Telixir.Error.new(:supergroup_required, "#{what} needs a supergroup or channel")}

  defp until!(nil), do: 0
  defp until!(%DateTime{} = at), do: DateTime.to_unix(at)

  defp until!(other),
    do: raise(ArgumentError, "until: expects a DateTime, got: #{inspect(other)}")

  defp rank!(nil), do: nil
  defp rank!(rank) when is_binary(rank), do: rank
  defp rank!(other), do: raise(ArgumentError, "rank: expects a string, got: #{inspect(other)}")

  defp names!(names, allowed, what, listed) when is_list(names) do
    case Enum.reject(names, &(&1 in allowed)) do
      [] -> Enum.uniq(names)
      unknown -> raise ArgumentError, "unknown #{what}: #{inspect(unknown)}; see #{listed}"
    end
  end

  defp names!(other, _allowed, what, _listed),
    do: raise(ArgumentError, "#{what}: expects a list of atoms, got: #{inspect(other)}")
end
