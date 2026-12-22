defmodule Telixir.ProfileTest do
  # Telixir.get_chat_info/3, Telixir.update_profile/2 and Telixir.set_username/3 against
  # FakeTelegram over
  # TCP: the requests built for each kind of peer, and what comes back.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  doctest Telixir.ChatInfo

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @bot 8

  setup do
    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: @me, password: nil}},
        directory: [
          FakeTelegram.directory_user(@me, first_name: "Me"),
          FakeTelegram.directory_user(@ana, username: "ana_rentals", first_name: "Ana"),
          FakeTelegram.directory_user(@bot,
            username: "listings_bot",
            flags: [:bot],
            bot_info_version: 1
          ),
          FakeTelegram.directory_channel(5, username: "listings", title: "Listings")
        ]
      )

    name = {:profile_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    %{client: name, fake: fake}
  end

  describe "get_chat_info/3" do
    test "a user: bio, pinned message, chats in common", %{client: client, fake: fake} do
      full = Defaults.object(:userFull, id: @ana, about: "Rentals", pinned_msg_id: 12)
      answer(fake, :"users.getFullUser", full, users: [user(@ana, "Ana")])

      assert {:ok, %Telixir.ChatInfo{} = info} = Telixir.get_chat_info(client, "@ana_rentals")
      assert %Telixir.User{id: @ana, first_name: "Ana"} = info.chat
      assert {info.about, info.pinned_message_id, info.members_count} == {"Rentals", 12, nil}
      assert info.common_chats_count == 0
      assert %{id: %{_: :inputUser, user_id: @ana}} = request(fake, :"users.getFullUser")
    end

    test "a bot: its description and commands", %{client: client, fake: fake} do
      commands = [Defaults.object(:botCommand, command: "offer", description: "Find homes")]
      bot_info = Defaults.object(:botInfo, description: "Finds homes", commands: commands)
      full = Defaults.object(:userFull, id: @bot, about: "", bot_info: bot_info)
      answer(fake, :"users.getFullUser", full, users: [user(@bot, "Listings")])

      info = Telixir.get_chat_info!(client, "@listings_bot")
      assert {info.about, info.bot_description} == {nil, "Finds homes"}
      assert info.bot_commands == [{"offer", "Find homes"}]
    end

    test "the account itself", %{client: client, fake: fake} do
      answer(fake, :"users.getFullUser", Defaults.object(:userFull, id: @me),
        users: [user(@me, "Me")]
      )

      assert {:ok, %Telixir.ChatInfo{chat: %Telixir.User{id: @me}}} =
               Telixir.get_chat_info(client, "me")

      assert %{id: %{_: :inputUserSelf}} = request(fake, :"users.getFullUser")
    end

    test "a channel: counts, invite link, linked chat, slow mode", %{client: client, fake: fake} do
      invite = Defaults.object(:chatInviteExported, link: "https://t.me/+abc", admin_id: @me)

      full =
        Defaults.object(:channelFull,
          id: 5,
          about: "Homes in Utrecht",
          participants_count: 1200,
          admins_count: 3,
          online_count: 40,
          exported_invite: invite,
          linked_chat_id: 6,
          slowmode_seconds: 30,
          pinned_msg_id: 99
        )

      answer(fake, :"channels.getFullChannel", full,
        chats: [FakeTelegram.directory_channel(5, title: "Listings")]
      )

      info = Telixir.get_chat_info!(client, "@listings")
      assert %Telixir.Chat{type: :channel, title: "Listings"} = info.chat
      assert {info.members_count, info.admins_count, info.online_count} == {1200, 3, 40}
      assert {info.invite_link, info.linked_chat_id} == {"https://t.me/+abc", -1_000_000_000_006}
      assert {info.slow_mode, info.pinned_message_id} == {30, 99}

      assert %{channel: %{_: :inputChannel, channel_id: 5}} =
               request(fake, :"channels.getFullChannel")
    end

    test "a basic group: its members counted", %{client: client, fake: fake} do
      member = Defaults.object(:chatParticipant, user_id: @ana, inviter_id: @me, date: 1)

      participants =
        Defaults.object(:chatParticipants, chat_id: 9, participants: [member, member])

      full = Defaults.object(:chatFull, id: 9, about: "", participants: participants)
      group = Defaults.object(:chat, id: 9, title: "Family", participants_count: 2, date: 1)
      answer(fake, :"messages.getFullChat", full, chats: [group])

      info = Telixir.get_chat_info!(client, -9)
      assert %Telixir.Chat{type: :group, title: "Family"} = info.chat
      assert {info.members_count, info.about, info.slow_mode} == {2, nil, nil}
      assert %{chat_id: 9} = request(fake, :"messages.getFullChat")
    end

    test "Telegram's refusals, and an answer without the peer", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"channels.getFullChannel", [{400, "CHANNEL_PRIVATE"}])

      assert {:error, %Telixir.Error{type: :channel_private}} =
               Telixir.get_chat_info(client, "@listings")

      answer(fake, :"users.getFullUser", Defaults.object(:userFull, id: @ana), users: [])

      assert {:error, %Telixir.Error{type: :protocol}} =
               Telixir.get_chat_info(client, "@ana_rentals")

      FakeTelegram.fail(fake.state, :"messages.getFullChat", [{:answer, true}])
      assert {:error, %Telixir.Error{type: :protocol}} = Telixir.get_chat_info(client, -9)

      answer(fake, :"messages.getFullChat", Defaults.object(:chatFull, id: 9), chats: [])
      assert_raise Telixir.Error, fn -> Telixir.get_chat_info!(client, -9) end
    end
  end

  describe "update_profile/2 and set_username/3" do
    test "sends only the fields given, and Telixir.me/2 sees the change", %{
      client: client,
      fake: fake
    } do
      FakeTelegram.fail(fake.state, :"account.updateProfile", [{:answer, user(@me, "Ana")}])

      assert {:ok, %Telixir.User{id: @me, first_name: "Ana"}} =
               Telixir.update_profile(client, first_name: "Ana", about: "")

      assert %{first_name: "Ana", about: ""} = request = request(fake, :"account.updateProfile")
      refute request[:last_name]
      assert {:ok, %Telixir.User{first_name: "Ana"}} = Telixir.me(client)
    end

    test "sets and removes the username", %{client: client, fake: fake} do
      named = Defaults.object(:user, id: @me, access_hash: 1, username: "ana_rentals")
      FakeTelegram.fail(fake.state, :"account.updateUsername", [{:answer, named}])
      assert %Telixir.User{username: "ana_rentals"} = Telixir.set_username!(client, "ana_rentals")
      assert %{username: "ana_rentals"} = request(fake, :"account.updateUsername")

      FakeTelegram.fail(fake.state, :"account.updateUsername", [{:answer, user(@me, "Me")}])
      assert {:ok, %Telixir.User{username: nil}} = Telixir.set_username(client, nil)
      assert %{username: ""} = request(fake, :"account.updateUsername")
    end

    test "Telegram's refusals", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"account.updateUsername", [{400, "USERNAME_OCCUPIED"}])

      assert {:error, %Telixir.Error{type: :username_occupied}} =
               Telixir.set_username(client, "taken_name")

      FakeTelegram.fail(fake.state, :"account.updateProfile", [{400, "ABOUT_TOO_LONG"}])

      assert {:error, %Telixir.Error{type: :about_too_long}} =
               Telixir.update_profile(client, about: "x")

      FakeTelegram.fail(fake.state, :"account.updateProfile", [{:answer, true}])

      assert {:error, %Telixir.Error{type: :protocol}} =
               Telixir.update_profile(client, last_name: "")

      FakeTelegram.fail(fake.state, :"account.updateProfile", [{400, "FIRSTNAME_INVALID"}])
      assert_raise Telixir.Error, fn -> Telixir.update_profile!(client, first_name: "A") end
    end

    test "checks its arguments before sending", %{client: client, fake: fake} do
      assert_raise ArgumentError, ~r/needs :first_name/, fn ->
        Telixir.update_profile(client, [])
      end

      assert_raise ArgumentError, ~r/first_name must be a string that isn't empty/, fn ->
        Telixir.update_profile(client, first_name: "")
      end

      assert_raise ArgumentError, ~r/about must be a string, got: 5/, fn ->
        Telixir.update_profile(client, about: 5)
      end

      for bad <- ["ana", "1ana_rentals", "ana_rentals_", "ana-rentals", String.duplicate("a", 33)] do
        assert_raise ArgumentError, ~r/not a Telegram username/, fn ->
          Telixir.set_username(client, bad)
        end
      end

      assert_raise ArgumentError, ~r/a string or nil/, fn ->
        Telixir.set_username(client, :ana)
      end

      refute request(fake, :"account.updateProfile")
      refute request(fake, :"account.updateUsername")
    end
  end

  defp user(id, first_name), do: FakeTelegram.directory_user(id, first_name: first_name)

  defp answer(fake, :"users.getFullUser", full, opts) do
    users = Keyword.get(opts, :users, [])
    object = %{_: :"users.userFull", full_user: full, chats: [], users: users}
    FakeTelegram.fail(fake.state, :"users.getFullUser", [{:answer, object}])
  end

  defp answer(fake, method, full, opts) do
    chats = Keyword.get(opts, :chats, [])
    object = %{_: :"messages.chatFull", full_chat: full, chats: chats, users: []}
    FakeTelegram.fail(fake.state, method, [{:answer, object}])
  end

  defp request(fake, method) do
    requests = for {^method, request} <- FakeTelegram.requests(fake), do: request
    List.last(requests)
  end
end
