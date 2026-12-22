defmodule Telixir.Test.Fake.Members do
  @moduledoc """
  Who is in the fake's groups and supergroups, and the requests that read or change it:
  listing (`channels.getParticipants`, `channels.getParticipant`, `messages.getFullChat`),
  bans, restrictions and admins (`channels.editBanned`, `channels.editAdmin`,
  `messages.deleteChatUser`, `messages.editChatAdmin`), leaving (`channels.leaveChannel`) and
  invite links (`messages.exportChatInvite`).

  Each change is pushed as `updateChannelParticipant` or `updateChatParticipant`, numbered by
  `qts` as Telegram numbers them, so a `Telixir.Handler`'s `handle_member/2` sees it.

  A member is kept as a record: `status` (`:creator`, `:admin`, `:member`, `:restricted` or
  `:banned`), `rights` and `restrictions` (atoms, as `Telixir.Member` has them), `until` (unix
  time, 0 for ever), `rank`, `by` (who added, promoted or banned them) and `date`.
  """

  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Objects

  @date 1_700_000_000

  @typedoc "A member, as the fake keeps it."
  @type entry :: %{
          status: :creator | :admin | :member | :restricted | :banned,
          rights: [atom()],
          restrictions: [atom()],
          until: non_neg_integer(),
          rank: String.t() | nil,
          by: integer(),
          date: integer()
        }

  @doc "Puts the account in group `chat_id` (Bot API style) as an admin with every right."
  @spec open(map(), integer()) :: map()
  def open(state, chat_id) do
    if Map.has_key?(state.members, chat_id) do
      state
    else
      admin = record(:admin, state.me.id, rights: Telixir.Member.admin_rights())
      %{state | members: Map.put(state.members, chat_id, %{state.me.id => admin})}
    end
  end

  @doc "`user_id`'s record in group `chat_id`, or `nil` when they aren't in it."
  @spec get(map(), integer(), integer()) :: entry() | nil
  def get(state, chat_id, user_id) do
    members = Map.get(state.members, chat_id, %{})
    Map.get(members, user_id)
  end

  @doc """
  Whether `user_id` may post in group `chat_id`: someone not in it is put in it first, as a
  member, without an update; a banned member, or one restricted from sending, may not.
  """
  @spec postable(map(), integer(), integer()) :: {:ok, map()} | {:error, String.t()}
  def postable(state, chat_id, user_id) do
    case get(state, chat_id, user_id) do
      nil -> {:ok, put(state, chat_id, user_id, record(:member, user_id, []))}
      %{status: :banned} -> {:error, "is banned from"}
      %{restrictions: restrictions} -> sendable(state, restrictions)
    end
  end

  defp sendable(state, restrictions) do
    if :send_messages in restrictions,
      do: {:error, "may not send messages in"},
      else: {:ok, state}
  end

  @doc """
  Changes `user_id`'s place in group `chat_id` to `new` (a record, or `nil` for out of it),
  done by `actor_id`. Returns the `updates` to push, or `nil` when nothing changed.
  """
  @spec change(map(), {integer(), integer()}, entry() | nil, integer()) :: {map() | nil, map()}
  def change(state, {chat_id, user_id}, new, actor_id) do
    old = get(state, chat_id, user_id)

    if old == new do
      {nil, state}
    else
      qts = state.qts + 1
      next = %{put(state, chat_id, user_id, new) | qts: qts}
      update = update({chat_id, user_id, actor_id}, {old, new}, qts)
      {Objects.updates([update], users(next, [user_id, actor_id]), [chat(next, chat_id)]), next}
    end
  end

  defp put(state, chat_id, user_id, nil) do
    members = Map.get(state.members, chat_id, %{})
    %{state | members: Map.put(state.members, chat_id, Map.delete(members, user_id))}
  end

  defp put(state, chat_id, user_id, record) do
    members = Map.get(state.members, chat_id, %{})
    %{state | members: Map.put(state.members, chat_id, Map.put(members, user_id, record))}
  end

  @doc "A record of `status`, made by `by`, with `fields` (`:rights`, `:restrictions`, ...)."
  @spec record(atom(), integer(), keyword()) :: entry()
  def record(status, by, fields) do
    base = %{status: status, rights: [], restrictions: [], until: 0, rank: nil, by: by}
    Map.merge(base, Map.new([{:date, @date} | fields]))
  end

  defp update({chat_id, user_id, actor_id}, {old, new}, qts) do
    base = %{
      date: @date + qts,
      actor_id: actor_id,
      user_id: user_id,
      prev_participant: old && participant(chat_id, user_id, old),
      new_participant: new && participant(chat_id, user_id, new),
      qts: qts
    }

    where =
      if Channels.chat?(chat_id),
        do: %{_: :updateChannelParticipant, channel_id: Channels.tl_id(chat_id)},
        else: %{_: :updateChatParticipant, chat_id: -chat_id}

    Map.merge(base, where)
  end

  @doc "The TL participant of `user_id`'s `record` in group `chat_id`."
  @spec participant(integer(), integer(), entry()) :: map()
  def participant(chat_id, user_id, record) do
    if Channels.chat?(chat_id),
      do: channel_participant(user_id, record),
      else: chat_participant(user_id, record)
  end

  defp channel_participant(user_id, %{status: :creator} = record) do
    rights = rights(:chatAdminRights, record.rights)
    %{_: :channelParticipantCreator, user_id: user_id, admin_rights: rights, rank: record.rank}
  end

  defp channel_participant(user_id, %{status: :admin} = record) do
    %{
      _: :channelParticipantAdmin,
      user_id: user_id,
      promoted_by: record.by,
      date: record.date,
      admin_rights: rights(:chatAdminRights, record.rights),
      rank: record.rank
    }
  end

  defp channel_participant(user_id, %{status: :member} = record),
    do: %{_: :channelParticipant, user_id: user_id, date: record.date}

  defp channel_participant(user_id, record) do
    banned = rights(:chatBannedRights, record.restrictions)

    %{
      _: :channelParticipantBanned,
      peer: %{_: :peerUser, user_id: user_id},
      kicked_by: record.by,
      date: record.date,
      banned_rights: Map.put(banned, :until_date, record.until)
    }
  end

  defp chat_participant(user_id, %{status: :creator}),
    do: %{_: :chatParticipantCreator, user_id: user_id}

  defp chat_participant(user_id, %{status: :admin} = record),
    do: %{_: :chatParticipantAdmin, user_id: user_id, inviter_id: record.by, date: record.date}

  defp chat_participant(user_id, record),
    do: %{_: :chatParticipant, user_id: user_id, inviter_id: record.by, date: record.date}

  defp rights(name, names) do
    set = Map.new(names, &{&1, true})
    Map.put(set, :_, name)
  end

  @doc "The TL users of `ids` the fake knows (the account among them, flagged `self`)."
  @spec users(map(), [integer()]) :: [map()]
  def users(state, ids) do
    for id <- Enum.uniq(ids), user = Map.get(state.users, id), user != nil do
      user
      |> Map.put(:self?, id == state.me.id)
      |> Objects.user()
    end
  end

  @doc "The TL chat of group `chat_id` (Bot API style): a `chat` or a `channel`."
  @spec chat(map(), integer()) :: map()
  def chat(state, chat_id) do
    if Channels.chat?(chat_id),
      do: Channels.tl_channel(state, Channels.tl_id(chat_id)),
      else: Objects.chat(state.groups[-chat_id])
  end
end
