defmodule Telixir.Member do
  @moduledoc """
  Someone's place in a group or channel: what `Telixir.stream_members/3` and `Telixir.get_member/4`
  give, and what a `Telixir.MemberUpdate` holds before and after a change.

    * `user_id`, and `user` (a `Telixir.User`) when Telegram sent it along
    * `chat_id` - the group's or channel's id, Bot API style
    * `status` - `:creator`, `:admin`, `:member`, `:restricted`, `:banned` or `:left`
    * `rights` - an admin's or the creator's rights, as atoms (`:delete_messages`,
      `:ban_users`, ...; the fields of TL `chatAdminRights`); `[]` for everyone else
    * `restrictions` - what a restricted member may not do (`:send_media`, `:send_polls`,
      ...; the fields of TL `chatBannedRights`); `[]` for everyone else
    * `until` - when a restriction or ban ends (`DateTime`), `nil` for forever or none
    * `rank` - the title shown next to an admin's name, or `nil`
    * `joined_at` - when they joined or were promoted (`DateTime`), when Telegram says
    * `invited_by`, `promoted_by`, `banned_by` - user ids, when Telegram says
    * `raw` - the TL `ChannelParticipant` or `ChatParticipant`; left out of `inspect/1`

  Basic groups only know creators, admins and members: their admins have no separate rights
  (`rights` is `[]`), and someone removed from one is simply not a member.
  """

  alias Telixir.TL.Api

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:user_id, :chat_id, :status]
  defstruct [
    :user_id,
    :user,
    :chat_id,
    :status,
    :until,
    :rank,
    :joined_at,
    :invited_by,
    :promoted_by,
    :banned_by,
    rights: [],
    restrictions: [],
    raw: nil
  ]

  @type status :: :creator | :admin | :member | :restricted | :banned | :left

  @type t :: %__MODULE__{
          user_id: integer(),
          user: Telixir.User.t() | nil,
          chat_id: integer(),
          status: status(),
          rights: [atom()],
          restrictions: [atom()],
          until: DateTime.t() | nil,
          rank: String.t() | nil,
          joined_at: DateTime.t() | nil,
          invited_by: integer() | nil,
          promoted_by: integer() | nil,
          banned_by: integer() | nil,
          raw: map() | nil
        }

  @doc """
  The admin rights `Telixir.promote/5` takes, as the fields of TL `chatAdminRights` (this layer's).

  ## Examples

      iex> :ban_users in Telixir.Member.admin_rights()
      true

  """
  @spec admin_rights() :: [atom()]
  def admin_rights do
    # Read from the schema at run time: telixir may not depend on Telixir.TL.Api at compile
    # time.
    {_required, optional, _objects} = Api.__fields__(:chatAdminRights)
    flags_only(optional)
  end

  @doc """
  The restrictions `Telixir.restrict/5` takes, as the fields of TL `chatBannedRights` (this
  layer's), `view_messages` aside: taking that away is a ban (`Telixir.ban/4`).

  ## Examples

      iex> :send_media in Telixir.Member.restrictions()
      true

  """
  @spec restrictions() :: [atom()]
  def restrictions do
    {_required, optional, _objects} = Api.__fields__(:chatBannedRights)
    # view_messages is what makes a ban a ban: it's the status, not a restriction.
    flags_only(optional) -- [:view_messages]
  end

  # The schema lists the flag words (`flags`) among the optional fields: they aren't rights.
  defp flags_only(optional), do: Enum.reject(optional, &(&1 in [:flags, :flags2]))

  @doc """
  Builds a member of chat `chat_id` (Bot API style) from a TL `ChannelParticipant` or
  `ChatParticipant`, with `users` (Telixir.User structs by id) for the `user` field.

  ## Examples

      iex> raw = %{_: :channelParticipantAdmin, user_id: 7, promoted_by: 1, date: 0,
      ...>   admin_rights: %{_: :chatAdminRights, ban_users: true, pin_messages: true},
      ...>   rank: "Mod"}
      iex> member = Telixir.Member.from_tl(raw, -1_000_000_000_005)
      iex> {member.status, member.rights, member.rank, member.promoted_by}
      {:admin, [:ban_users, :pin_messages], "Mod", 1}

      iex> raw = %{_: :channelParticipantBanned, peer: %{_: :peerUser, user_id: 8}, kicked_by: 1,
      ...>   date: 0, banned_rights: %{_: :chatBannedRights, send_media: true, until_date: 0}}
      iex> member = Telixir.Member.from_tl(raw, -1_000_000_000_005)
      iex> {member.status, member.restrictions, member.until}
      {:restricted, [:send_media], nil}

  """
  @spec from_tl(map(), integer(), %{optional(integer()) => Telixir.User.t()}) :: t()
  def from_tl(participant, chat_id, users \\ %{}) do
    user_id = user_id(participant)
    fields = fields(participant)
    base = %{user_id: user_id, user: Map.get(users, user_id), chat_id: chat_id, raw: participant}
    struct!(__MODULE__, Map.merge(base, fields))
  end

  defp user_id(%{user_id: id}) when is_integer(id), do: id
  defp user_id(%{peer: %{_: :peerUser, user_id: id}}), do: id
  defp user_id(%{peer: %{_: :peerChannel, channel_id: id}}), do: Telixir.Peer.id(:channel, id)
  defp user_id(%{peer: %{_: :peerChat, chat_id: id}}), do: Telixir.Peer.id(:chat, id)

  defp fields(%{_: :channelParticipantCreator} = participant) do
    rights = set(Map.get(participant, :admin_rights), admin_rights())
    %{status: :creator, rights: rights, rank: Map.get(participant, :rank)}
  end

  # A basic group's creator holds every right, though TL doesn't list them.
  defp fields(%{_: :chatParticipantCreator} = participant),
    do: %{status: :creator, rights: admin_rights(), rank: Map.get(participant, :rank)}

  defp fields(%{_: :channelParticipantAdmin} = participant) do
    %{
      status: :admin,
      rights: set(participant.admin_rights, admin_rights()),
      rank: Map.get(participant, :rank),
      joined_at: date(Map.get(participant, :date)),
      invited_by: Map.get(participant, :inviter_id),
      promoted_by: Map.get(participant, :promoted_by)
    }
  end

  defp fields(%{_: :chatParticipantAdmin} = participant) do
    %{
      status: :admin,
      rank: Map.get(participant, :rank),
      joined_at: date(Map.get(participant, :date)),
      invited_by: Map.get(participant, :inviter_id)
    }
  end

  defp fields(%{_: :channelParticipantBanned, banned_rights: rights} = participant) do
    banned? = Map.get(rights, :view_messages) == true

    %{
      status: if(banned?, do: :banned, else: :restricted),
      restrictions: if(banned?, do: [], else: set(rights, restrictions())),
      until: until(Map.get(rights, :until_date)),
      rank: Map.get(participant, :rank),
      joined_at: date(Map.get(participant, :date)),
      banned_by: Map.get(participant, :kicked_by)
    }
  end

  defp fields(%{_: :channelParticipantLeft}), do: %{status: :left}

  defp fields(%{_: kind} = participant)
       when kind in [:channelParticipant, :channelParticipantSelf, :chatParticipant] do
    %{
      status: :member,
      rank: Map.get(participant, :rank),
      joined_at: date(Map.get(participant, :date)),
      invited_by: Map.get(participant, :inviter_id)
    }
  end

  defp set(nil, _names), do: []
  defp set(rights, names), do: for(name <- names, Map.get(rights, name) == true, do: name)

  defp date(nil), do: nil
  defp date(0), do: nil
  defp date(unix), do: DateTime.from_unix!(unix)

  # 0 is Telegram's "forever".
  defp until(nil), do: nil
  defp until(0), do: nil
  defp until(unix), do: DateTime.from_unix!(unix)
end
