defmodule Telixir.MemberUpdateTest do
  use ExUnit.Case, async: true

  doctest Telixir.Member
  doctest Telixir.Invite
  doctest Telixir.MemberUpdate

  alias Telixir.TL.Defaults

  @member %{_: :channelParticipant, user_id: 7, date: 1_700_000_000}
  @admin %{
    _: :channelParticipantAdmin,
    user_id: 7,
    promoted_by: 42,
    date: 1_700_000_000,
    admin_rights: %{_: :chatAdminRights, pin_messages: true}
  }
  @creator %{
    _: :channelParticipantCreator,
    user_id: 7,
    admin_rights: %{_: :chatAdminRights}
  }
  @left %{_: :channelParticipantLeft, peer: %{_: :peerUser, user_id: 7}}

  test "what changed, from the member before and after" do
    cases = [
      {nil, @member, :joined},
      {@left, @member, :joined},
      {banned(), @member, :joined},
      {nil, @admin, :joined},
      {@member, nil, :left},
      {@member, @left, :left},
      {restricted(), @left, :left},
      {@member, banned(), :banned},
      {@admin, banned(), :banned},
      {@member, @admin, :promoted},
      {restricted(), @admin, :promoted},
      {@admin, @member, :demoted},
      {@creator, @admin, :updated},
      {@admin, restricted(), :demoted},
      {@member, restricted(), :restricted},
      {restricted(), @member, :updated},
      {@admin, %{@admin | admin_rights: %{_: :chatAdminRights}}, :updated},
      {banned(), banned(), :updated}
    ]

    for {old, new, change} <- cases do
      assert %Telixir.MemberUpdate{change: ^change} = from(old, new),
             "#{inspect(old && old._)} -> #{inspect(new && new._)} should be #{change}"
    end
  end

  test "who, by whom, when, and by which link; a basic group's change" do
    ana = Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana")
    me = Defaults.object(:user, id: 42, access_hash: 420, first_name: "Me")
    invite = %{_: :chatInviteExported, link: "https://t.me/+abc", admin_id: 42, date: 0}

    update = %{
      _: :updateChannelParticipant,
      channel_id: 5,
      user_id: 7,
      actor_id: 42,
      date: 1_700_000_000,
      qts: 3,
      new_participant: @member,
      invite: invite
    }

    change = Telixir.MemberUpdate.from_tl(update, %{users: [ana, me]}, :bot)

    assert %Telixir.MemberUpdate{
             chat_id: -1_000_000_000_005,
             user: %Telixir.User{first_name: "Ana"},
             actor_id: 42,
             actor: %Telixir.User{first_name: "Me"},
             invite: %Telixir.Invite{link: "https://t.me/+abc"},
             date: ~U[2023-11-14 22:13:20Z],
             client: :bot
           } = change

    assert change.new.user.first_name == "Ana"

    basic = %{
      _: :updateChatParticipant,
      chat_id: 3,
      user_id: 7,
      actor_id: 42,
      date: 1_700_000_000,
      qts: 4,
      prev_participant: %{_: :chatParticipant, user_id: 7, inviter_id: 42, date: 0}
    }

    assert %Telixir.MemberUpdate{chat_id: -3, change: :left, new: nil, invite: nil} =
             Telixir.MemberUpdate.from_tl(basic, %{}, :bot)
  end

  test "a channel as a banned member; the forms Telixir.Invite doesn't map" do
    banned_channel = %{
      _: :channelParticipantBanned,
      peer: %{_: :peerChannel, channel_id: 9},
      kicked_by: 42,
      date: 0,
      banned_rights: %{_: :chatBannedRights, view_messages: true, until_date: 0}
    }

    assert %Telixir.Member{user_id: -1_000_000_000_009, status: :banned} =
             Telixir.Member.from_tl(banned_channel, -1_000_000_000_005)

    assert %Telixir.Member{status: :left, user_id: 7} =
             Telixir.Member.from_tl(@left, -1_000_000_000_005)

    assert Telixir.Invite.from_tl(%{_: :chatInvitePublicJoinRequests}) == nil
  end

  defp from(old, new) do
    update =
      %{
        _: :updateChannelParticipant,
        channel_id: 5,
        user_id: 7,
        actor_id: 42,
        date: 1_700_000_000,
        qts: 1
      }
      |> put(:prev_participant, old)
      |> put(:new_participant, new)

    Telixir.MemberUpdate.from_tl(update, %{users: []}, :bot)
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp banned, do: participant_banned(%{view_messages: true})
  defp restricted, do: participant_banned(%{send_media: true})

  defp participant_banned(rights) do
    %{
      _: :channelParticipantBanned,
      peer: %{_: :peerUser, user_id: 7},
      kicked_by: 42,
      date: 1_700_000_000,
      banned_rights: Map.merge(%{_: :chatBannedRights, until_date: 0}, rights)
    }
  end

  # The schema lists the flag word among a constructor's optional fields: it isn't a right.
  test "the rights and restrictions lists hold only rights" do
    for list <- [Telixir.Member.admin_rights(), Telixir.Member.restrictions()] do
      refute :flags in list
      assert list != []
    end

    assert :ban_users in Telixir.Member.admin_rights()
    assert :send_messages in Telixir.Member.restrictions()
    refute :view_messages in Telixir.Member.restrictions()

    assert_raise ArgumentError, ~r/unknown rights: \[:flags\]/, fn ->
      Telixir.promote(:no_client, "@listings", "@ana", [:flags])
    end
  end
end
