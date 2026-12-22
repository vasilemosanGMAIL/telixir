defmodule Telixir.MembersTest do
  # Members of groups and channels, bans, promotions, joining and invite links, against
  # FakeTelegram over TCP.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @bob 8
  @cara 9
  @dan 10
  @group -1_000_000_000_005
  @family -3
  @channel_input %{_: :inputChannel, channel_id: 5, access_hash: 50}
  @ana_peer %{_: :inputPeerUser, user_id: @ana, access_hash: 70}
  @ana_user %{_: :inputUser, user_id: @ana, access_hash: 70}

  describe "Telixir.stream_members/3" do
    test "a supergroup's members, with their users, rights and restrictions" do
      %{client: client, fake: fake} = setup_client()

      members = list(client, "@listings")

      assert [creator, admin, bot, restricted] = members
      assert %Telixir.Member{user_id: @me, status: :creator, chat_id: @group} = creator
      assert :ban_users in creator.rights

      assert %Telixir.Member{user_id: @ana, status: :admin, rank: "Mod", promoted_by: @me} = admin
      assert admin.rights == [:delete_messages, :ban_users]
      assert %Telixir.User{first_name: "Ana"} = admin.user
      assert admin.joined_at == ~U[2023-11-14 22:13:20Z]

      assert %Telixir.Member{user_id: @bob, status: :member, user: %Telixir.User{bot?: true}} =
               bot

      assert %Telixir.Member{user_id: @dan, status: :restricted, banned_by: @me} = restricted
      assert restricted.restrictions == [:send_media, :send_polls]
      assert restricted.until == ~U[2030-01-01 00:00:00Z]

      assert [request] = FakeTelegram.actions(fake, :"channels.getParticipants")

      assert %{
               channel: @channel_input,
               filter: %{_: :channelParticipantsRecent},
               offset: 0,
               limit: 200
             } = request
    end

    test "filters and search, as Telegram's" do
      %{client: client, fake: fake} = setup_client()

      ids = fn opts ->
        ids(client, "@listings", opts)
      end

      assert ids.(filter: :admins) == [@me, @ana]
      assert ids.(filter: :bots) == [@bob]

      assert [%Telixir.Member{status: :banned, restrictions: [], until: nil}] =
               list(client, "@listings", filter: :banned)

      assert ids.(filter: :restricted) == [@dan]
      assert ids.(search: "an") == [@ana, @dan]
      assert ids.(filter: :banned, search: "zzz") == []

      filters =
        for %{filter: filter} <- FakeTelegram.actions(fake, :"channels.getParticipants"),
            do: filter

      assert filters == [
               %{_: :channelParticipantsAdmins},
               %{_: :channelParticipantsBots},
               %{_: :channelParticipantsKicked, q: ""},
               %{_: :channelParticipantsBanned, q: ""},
               %{_: :channelParticipantsSearch, q: "an"},
               %{_: :channelParticipantsKicked, q: "zzz"}
             ]
    end

    test "pages of 200 as the stream is read, and no more than :limit needs" do
      crowd = for id <- 1_000..1_449, do: participant(:channelParticipant, user_id: id, date: 0)
      users = for id <- 1_000..1_449, do: FakeTelegram.directory_user(id)

      %{client: client, fake: fake} =
        setup_client(members: %{{:channel, 5} => crowd}, users: users)

      stream = Telixir.stream_members(client, "@listings")
      assert FakeTelegram.actions(fake, :"channels.getParticipants") == []

      assert Enum.count(stream) == 450

      offsets =
        for %{offset: offset} <- FakeTelegram.actions(fake, :"channels.getParticipants"),
            do: offset

      assert offsets == [0, 200, 400]

      assert length(list(client, "@listings", limit: 250)) == 250
      assert length(FakeTelegram.actions(fake, :"channels.getParticipants")) == 5
      assert list(client, "@listings", limit: 0) == []
    end

    test "a basic group's members come in one request; filters apply here" do
      %{client: client, fake: fake} = setup_client()

      assert [creator, admin, member] = list(client, @family)
      assert %Telixir.Member{user_id: @me, status: :creator, chat_id: @family} = creator
      assert creator.rights == Telixir.Member.admin_rights()
      assert %Telixir.Member{user_id: @ana, status: :admin, rights: [], invited_by: @me} = admin

      assert %Telixir.Member{user_id: @bob, status: :member, user: %Telixir.User{bot?: true}} =
               member

      ids = fn opts -> ids(client, @family, opts) end
      assert ids.(filter: :admins) == [@me, @ana]
      assert ids.(filter: :bots) == [@bob]
      assert ids.(filter: :banned) == []
      assert ids.(search: "ANA") == [@ana]
      assert ids.(limit: 1) == [@me]

      assert [%{chat_id: 3} | _rest] = FakeTelegram.actions(fake, :"messages.getFullChat")
    end

    test "errors raise while the stream is read; bad options raise at once" do
      %{client: client, fake: fake} = setup_client()

      :ok =
        FakeTelegram.fail(fake.state, :"channels.getParticipants", [{400, "CHAT_ADMIN_REQUIRED"}])

      assert_raise Telixir.Error, ~r/CHAT_ADMIN_REQUIRED/, fn ->
        list(client, "@listings")
      end

      assert_raise Telixir.Error, ~r/isn't a group or channel/, fn ->
        list(client, "@ana")
      end

      assert_raise ArgumentError, ~r/filter: not a valid value, got: :owners/, fn ->
        Telixir.stream_members(client, "@listings", filter: :owners)
      end

      assert_raise ArgumentError, ~r/search: works with filter: :all/, fn ->
        Telixir.stream_members(client, "@listings", filter: :admins, search: "ana")
      end

      assert_raise ArgumentError, ~r/limit: not a valid value/, fn ->
        Telixir.stream_members(client, "@listings", limit: -1)
      end
    end
  end

  describe "Telixir.get_member/4" do
    test "one member of a supergroup or basic group; someone not in it" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, %Telixir.Member{status: :admin, rights: [:delete_messages, :ban_users]}} =
               Telixir.get_member(client, "@listings", "@ana")

      assert [%{channel: @channel_input, participant: @ana_peer}] =
               FakeTelegram.actions(fake, :"channels.getParticipant")

      assert %Telixir.Member{status: :creator} = Telixir.get_member!(client, "@listings", "me")

      assert {:error, %Telixir.Error{type: :user_not_participant}} =
               Telixir.get_member(client, "@listings", "@cara_new")

      assert %Telixir.Member{status: :admin, chat_id: @family} =
               Telixir.get_member!(client, @family, "@ana")

      assert {:error, %Telixir.Error{type: :user_not_participant}} =
               Telixir.get_member(client, @family, "@cara_new")

      assert_raise Telixir.Error, ~r/USER_NOT_PARTICIPANT/, fn ->
        Telixir.get_member!(client, @family, "@cara_new")
      end

      assert {:error, %Telixir.Error{type: :peer_invalid}} =
               Telixir.get_member(client, "@listings", "@listings")
    end
  end

  describe "bans, restrictions and promotions" do
    test "a supergroup: ban (timed), unban, kick, restrict, promote" do
      %{client: client, fake: fake} = setup_client()

      assert :ok = Telixir.ban(client, "@listings", "@ana")
      assert :ok = Telixir.ban!(client, "@listings", "@ana", until: ~U[2030-01-01 00:00:00Z])
      assert :ok = Telixir.unban!(client, "@listings", "@ana")
      assert :ok = Telixir.kick!(client, "@listings", "@ana")

      assert :ok =
               Telixir.restrict!(client, "@listings", "@ana", [
                 :send_media,
                 :send_media,
                 :send_polls
               ])

      assert :ok =
               Telixir.restrict(client, "@listings", "@ana", [], until: ~U[2030-01-01 00:00:00Z])

      rights =
        for %{participant: @ana_peer, channel: @channel_input} = request <-
              FakeTelegram.actions(fake, :"channels.editBanned"),
            do: set(request.banned_rights)

      assert rights == [
               {[:view_messages], 0},
               {[:view_messages], 1_893_456_000},
               {[], 0},
               # A kick: banned, and lifted at once.
               {[:view_messages], 0},
               {[], 0},
               {[:send_media, :send_polls], 0},
               {[], 1_893_456_000}
             ]

      assert :ok =
               Telixir.promote!(client, "@listings", "@ana", [:ban_users, :pin_messages],
                 rank: "Mod"
               )

      assert :ok = Telixir.promote(client, "@listings", "@ana", [])

      assert [promoted, demoted] = FakeTelegram.actions(fake, :"channels.editAdmin")

      assert %{channel: @channel_input, user_id: @ana_user, rank: "Mod"} = promoted
      assert set(promoted.admin_rights) == {[:ban_users, :pin_messages], nil}
      assert set(demoted.admin_rights) == {[], nil}
      assert Map.get(demoted, :rank) == nil
    end

    test "a basic group: removing and admins; what needs a supergroup" do
      %{client: client, fake: fake} = setup_client()

      assert :ok = Telixir.ban!(client, @family, "@ana")
      assert :ok = Telixir.kick!(client, @family, "@ana")
      assert :ok = Telixir.unban!(client, @family, "@ana")
      assert :ok = Telixir.promote!(client, @family, "@ana", [:ban_users])
      assert :ok = Telixir.promote!(client, @family, "@ana", [])

      assert [%{chat_id: 3, user_id: @ana_user}, %{chat_id: 3, user_id: @ana_user}] =
               FakeTelegram.actions(fake, :"messages.deleteChatUser")

      assert [%{is_admin: true}, %{is_admin: false}] =
               FakeTelegram.actions(fake, :"messages.editChatAdmin")

      for result <- [
            Telixir.ban(client, @family, "@ana", until: ~U[2030-01-01 00:00:00Z]),
            Telixir.restrict(client, @family, "@ana", [:send_media]),
            Telixir.promote(client, @family, "@ana", [:ban_users], rank: "Mod")
          ] do
        assert {:error, %Telixir.Error{type: :supergroup_required, message: message}} = result
        assert message =~ "needs a supergroup or channel"
      end

      assert_raise Telixir.Error, ~r/needs a supergroup or channel/, fn ->
        Telixir.restrict!(client, @family, "@ana", [:send_media])
      end
    end

    test "Telegram's errors; wrong arguments raise" do
      %{client: client, fake: fake} = setup_client()
      :ok = FakeTelegram.fail(fake.state, :"channels.editBanned", [{400, "CHAT_ADMIN_REQUIRED"}])

      assert {:error, %Telixir.Error{type: :chat_admin_required}} =
               Telixir.ban(client, "@listings", "@ana")

      assert {:error, %Telixir.Error{type: :peer_unknown}} =
               Telixir.kick(client, "@listings", 123_456)

      assert {:error, %Telixir.Error{type: :peer_invalid}} = Telixir.kick(client, "@ana", "@ana")

      assert_raise ArgumentError, ~r/unknown restrictions: \[:view_messages\]/, fn ->
        Telixir.restrict(client, "@listings", "@ana", [:view_messages])
      end

      assert_raise ArgumentError,
                   ~r/unknown rights: \[:fly\]; see Telixir.Member.admin_rights/,
                   fn ->
                     Telixir.promote(client, "@listings", "@ana", [:fly])
                   end

      assert_raise ArgumentError, ~r/rights: expects a list of atoms/, fn ->
        Telixir.promote(client, "@listings", "@ana", :all)
      end

      assert_raise ArgumentError, ~r/until: expects a DateTime, got: "tomorrow"/, fn ->
        Telixir.ban(client, "@listings", "@ana", until: "tomorrow")
      end

      assert_raise ArgumentError, ~r/rank: expects a string/, fn ->
        Telixir.promote(client, "@listings", "@ana", [], rank: :mod)
      end
    end
  end

  describe "joining, leaving and invite links" do
    test "join by a public name or any form of invite link; leave" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, %Telixir.Chat{id: @group, type: :supergroup}} =
               Telixir.join_chat(client, "@listings")

      for link <- [
            "https://t.me/+AbC-12_x",
            "t.me/joinchat/AbC-12_x",
            "https://telegram.me/+AbC-12_x/",
            "tg://join?invite=AbC-12_x"
          ] do
        assert %Telixir.Chat{id: @group} = Telixir.join_chat!(client, link)
      end

      assert [%{channel: @channel_input}] = FakeTelegram.actions(fake, :"channels.joinChannel")
      imports = FakeTelegram.actions(fake, :"messages.importChatInvite")
      assert Enum.map(imports, & &1.hash) == List.duplicate("AbC-12_x", 4)

      assert {:error, %Telixir.Error{type: :invite_hash_invalid}} =
               Telixir.join_chat(client, "https://t.me/+expired")

      assert {:error, %Telixir.Error{type: :peer_invalid, message: message}} =
               Telixir.join_chat(client, @family)

      assert message =~ "joined by an invite link"

      assert :ok = Telixir.leave_chat!(client, "@listings")
      assert :ok = Telixir.leave_chat(client, @family)
      assert [%{channel: @channel_input}] = FakeTelegram.actions(fake, :"channels.leaveChannel")

      assert [%{chat_id: 3, user_id: %{_: :inputUserSelf}}] =
               FakeTelegram.actions(fake, :"messages.deleteChatUser")
    end

    test "invite links, with their options" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, %Telixir.Invite{link: "https://t.me/+fake" <> _code, revoked?: false} = invite} =
               Telixir.create_invite_link(client, "@listings",
                 expires: ~U[2030-01-01 00:00:00Z],
                 usage_limit: 10,
                 title: "Fair"
               )

      assert {invite.expires_at, invite.usage_limit, invite.title, invite.creator_id} ==
               {~U[2030-01-01 00:00:00Z], 10, "Fair", 42}

      assert %Telixir.Invite{request_needed?: true, usage_limit: nil} =
               Telixir.create_invite_link!(client, @family, request_needed: true)

      assert [first, second] = FakeTelegram.actions(fake, :"messages.exportChatInvite")
      assert %{expire_date: 1_893_456_000, usage_limit: 10, title: "Fair"} = first
      assert %{peer: %{_: :inputPeerChat, chat_id: 3}, request_needed: true} = second

      assert_raise ArgumentError, ~r/usage_limit: can't go with request_needed: true/, fn ->
        Telixir.create_invite_link(client, @family, request_needed: true, usage_limit: 5)
      end

      assert_raise ArgumentError, ~r/usage_limit: expects 1 to 99999, got: 0/, fn ->
        Telixir.create_invite_link(client, @family, usage_limit: 0)
      end

      assert_raise ArgumentError, ~r/expires: expects a DateTime/, fn ->
        Telixir.create_invite_link(client, @family, expires: 60)
      end

      assert_raise ArgumentError, ~r/request_needed: expects a boolean/, fn ->
        Telixir.create_invite_link(client, @family, request_needed: "yes")
      end

      assert_raise ArgumentError, ~r/title: expects a string/, fn ->
        Telixir.create_invite_link(client, @family, title: :fair)
      end
    end
  end

  defp list(client, chat, opts \\ []) do
    stream = Telixir.stream_members(client, chat, opts)
    Enum.to_list(stream)
  end

  defp ids(client, chat, opts) do
    members = list(client, chat, opts)
    Enum.map(members, & &1.user_id)
  end

  defp setup_client(extra \\ []) do
    {members, rest} = Keyword.pop(extra, :members, members())
    {users, client_opts} = Keyword.pop(rest, :users, [])

    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: @me, password: nil}},
        directory:
          [
            FakeTelegram.directory_user(@me, first_name: "Me"),
            FakeTelegram.directory_user(@ana, username: "ana", first_name: "Ana"),
            FakeTelegram.directory_user(@bob,
              username: "bob",
              first_name: "Bob",
              bot: true,
              bot_info_version: 1
            ),
            FakeTelegram.directory_user(@cara, username: "cara", first_name: "Cara"),
            FakeTelegram.directory_user(@dan, username: "dan", first_name: "Dan"),
            FakeTelegram.directory_user(11, username: "cara_new", first_name: "Carla"),
            FakeTelegram.directory_channel(5,
              username: "listings",
              title: "Listings",
              megagroup: true,
              broadcast: false
            ),
            Defaults.object(:chat, id: 3, title: "Family", participants_count: 3)
          ] ++ users,
        members: members,
        invites: %{"AbC-12_x" => 5},
        updates_state: %{pts: 1_000, qts: 0, seq: 0, date: 0}
      )

    name = {:members_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts ++ client_opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    %{client: name, fake: fake}
  end

  # The rights a request turned on, and its until_date: the fake decodes every flag.
  defp set(rights) do
    on = for {key, true} <- rights, do: key
    {Enum.sort(on), Map.get(rights, :until_date)}
  end

  defp participant(name, fields), do: Defaults.object(name, fields)

  defp members do
    all_rights = Map.new(Telixir.Member.admin_rights(), &{&1, true})

    %{
      {:channel, 5} => [
        participant(:channelParticipantCreator,
          user_id: @me,
          admin_rights: Map.put(all_rights, :_, :chatAdminRights)
        ),
        participant(:channelParticipantAdmin,
          user_id: @ana,
          promoted_by: @me,
          date: 1_700_000_000,
          admin_rights: %{_: :chatAdminRights, delete_messages: true, ban_users: true},
          rank: "Mod"
        ),
        participant(:channelParticipant, user_id: @bob, date: 1_700_000_000),
        participant(:channelParticipantBanned,
          peer: %{_: :peerUser, user_id: @cara},
          kicked_by: @me,
          date: 1_700_000_000,
          banned_rights: %{_: :chatBannedRights, view_messages: true, until_date: 0}
        ),
        participant(:channelParticipantBanned,
          peer: %{_: :peerUser, user_id: @dan},
          kicked_by: @me,
          date: 1_700_000_000,
          banned_rights: %{
            _: :chatBannedRights,
            send_media: true,
            send_polls: true,
            until_date: 1_893_456_000
          }
        )
      ],
      {:chat, 3} => [
        participant(:chatParticipantCreator, user_id: @me),
        participant(:chatParticipantAdmin, user_id: @ana, inviter_id: @me, date: 1_700_000_000),
        participant(:chatParticipant, user_id: @bob, inviter_id: @ana, date: 1_700_000_000)
      ]
    }
  end
end
