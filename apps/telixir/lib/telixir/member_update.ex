defmodule Telixir.MemberUpdate do
  @moduledoc """
  A change to someone's place in a group or channel, as `c:Telixir.Handler.handle_member/2` gets
  it: they joined, left, were banned, restricted, promoted or demoted.

    * `chat_id` - the group or channel (`Telixir.Peer` id)
    * `user_id`, and `user` (a `Telixir.User`) when Telegram sent it along
    * `actor_id`, and `actor` - who made the change (the member themselves when they joined
      or left)
    * `change` - what happened, worked out from `old` and `new`: `:joined`, `:left`,
      `:banned`, `:restricted`, `:promoted`, `:demoted`, or `:updated` (another change, a
      new rank, say)
    * `old`, `new` - their place before and after, as `Telixir.Member`s; `nil` when they weren't
      (or no longer are) in the chat
    * `invite` - the `Telixir.Invite` they joined by, when they did
    * `date` - when, as a `DateTime`
    * `client` - the client it came from

  Bots get these for chats where they're admins. A user account gets them for some changes
  only (its own, mostly): there, someone joining or leaving shows as a service message
  (`Telixir.Message`'s `action`), which `c:Telixir.Handler.handle_message/2` gets.
  """

  @enforce_keys [:chat_id, :user_id, :change]
  defstruct [
    :chat_id,
    :user_id,
    :user,
    :actor_id,
    :actor,
    :change,
    :old,
    :new,
    :invite,
    :date,
    :client
  ]

  @type change :: :joined | :left | :banned | :restricted | :promoted | :demoted | :updated

  @type t :: %__MODULE__{
          chat_id: integer(),
          user_id: integer(),
          user: Telixir.User.t() | nil,
          actor_id: integer() | nil,
          actor: Telixir.User.t() | nil,
          change: change(),
          old: Telixir.Member.t() | nil,
          new: Telixir.Member.t() | nil,
          invite: Telixir.Invite.t() | nil,
          date: DateTime.t() | nil,
          client: term()
        }

  @doc """
  Builds the change from a TL `updateChannelParticipant` or `updateChatParticipant`, and the
  users it came with (`%{users: [...]}`).

  ## Examples

      iex> update = %{_: :updateChannelParticipant, channel_id: 5, user_id: 7, actor_id: 7,
      ...>   date: 1_700_000_000, qts: 1,
      ...>   new_participant: %{_: :channelParticipant, user_id: 7, date: 1_700_000_000}}
      iex> change = Telixir.MemberUpdate.from_tl(update, %{users: []}, :bot)
      iex> {change.chat_id, change.change, change.new.status, change.old}
      {-1000000000005, :joined, :member, nil}

  """
  @spec from_tl(map(), map(), term()) :: t()
  def from_tl(%{_: kind} = update, entities, client)
      when kind in [:updateChannelParticipant, :updateChatParticipant] do
    chat_id = chat_id(update)
    users = users(entities)
    old = member(Map.get(update, :prev_participant), chat_id, users)
    new = member(Map.get(update, :new_participant), chat_id, users)
    actor_id = Map.get(update, :actor_id)

    %__MODULE__{
      chat_id: chat_id,
      user_id: update.user_id,
      user: Map.get(users, update.user_id),
      actor_id: actor_id,
      actor: Map.get(users, actor_id),
      change: change(status(old), status(new)),
      old: old,
      new: new,
      invite: invite(Map.get(update, :invite)),
      date: date(Map.get(update, :date)),
      client: client
    }
  end

  defp users(entities) do
    list = Map.get(entities, :users, [])
    Map.new(list, &{&1.id, Telixir.User.from_tl(&1)})
  end

  defp chat_id(%{_: :updateChannelParticipant, channel_id: id}), do: Telixir.Peer.id(:channel, id)
  defp chat_id(%{_: :updateChatParticipant, chat_id: id}), do: Telixir.Peer.id(:chat, id)

  # channelParticipantLeft is "not in the chat", as no participant is.
  defp member(nil, _chat_id, _users), do: nil
  defp member(%{_: :channelParticipantLeft}, _chat_id, _users), do: nil

  defp member(participant, chat_id, users),
    do: Telixir.Member.from_tl(participant, chat_id, users)

  @admins [:creator, :admin]
  @outside [nil, :left, :banned]

  # Coming in or going out first; then, for someone who stays, their rank.
  defp change(before, now) when before in @outside and now not in @outside, do: :joined
  defp change(before, :banned) when before != :banned, do: :banned
  defp change(before, now) when before not in @outside and now in [nil, :left], do: :left
  defp change(before, now), do: rank_change(before, now)

  defp rank_change(before, now) when before not in @admins and now in @admins, do: :promoted
  defp rank_change(before, now) when before in @admins and now not in @admins, do: :demoted
  defp rank_change(before, :restricted) when before != :restricted, do: :restricted
  defp rank_change(_before, _now), do: :updated

  defp status(nil), do: nil
  defp status(%Telixir.Member{status: status}), do: status

  defp invite(nil), do: nil
  defp invite(invite), do: Telixir.Invite.from_tl(invite)

  defp date(nil), do: nil
  defp date(unix), do: DateTime.from_unix!(unix)
end
