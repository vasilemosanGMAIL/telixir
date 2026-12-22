defmodule Telixir.Test.Fake.ProfileTest do
  # Telixir.get_chat_info/3, Telixir.update_profile/2 and Telixir.set_username/3 on
  # Telixir.Test.Fake.
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake
  alias Telixir.Test.Fake.ProfileRequests
  alias Telixir.Test.Fake.Server

  test "a user's info, and the bot's own, with its command menu" do
    fake = Fake.start()
    ana = Fake.user(fake, "@ana")

    assert {:ok, %Telixir.ChatInfo{chat: %Telixir.User{id: id}, about: nil}} =
             Telixir.get_chat_info(fake.client, "@ana")

    assert id == ana.id

    :ok = Telixir.set_commands(fake.client, [{"offer", "Find homes"}])
    info = Telixir.get_chat_info!(fake.client, "me")
    assert %Telixir.User{bot?: true} = info.chat
    assert info.bot_commands == [{"offer", "Find homes"}]
  end

  test "a supergroup's info counts its members and admins" do
    fake = Fake.start()
    group = Fake.supergroup(fake, "Listings")
    Fake.join(fake, "@ana_visser", group)
    Fake.join(fake, "@bo_vries", group)

    info = Telixir.get_chat_info!(fake.client, group)
    assert %Telixir.Chat{type: :supergroup, title: "Listings"} = info.chat
    assert {info.members_count, info.admins_count} == {3, 1}

    :ok = Telixir.ban(fake.client, group, "@bo_vries")
    assert %Telixir.ChatInfo{members_count: 2} = Telixir.get_chat_info!(fake.client, group)
  end

  test "the account changes its name, bio and username" do
    fake = Fake.start(me: %{first_name: "Agent", bot?: false})

    assert {:ok, %Telixir.User{first_name: "Ana", last_name: "Visser"}} =
             Telixir.update_profile(fake.client,
               first_name: "Ana",
               last_name: "Visser",
               about: "Rentals"
             )

    assert %Telixir.ChatInfo{about: "Rentals"} = Telixir.get_chat_info!(fake.client, "me")
    assert %{first_name: "Ana"} = Fake.me(fake)
    assert %Telixir.User{last_name: nil} = Telixir.update_profile!(fake.client, last_name: "")

    assert %Telixir.User{username: "ana_rentals"} =
             Telixir.set_username!(fake.client, "ana_rentals")

    assert %{username: "ana_rentals"} = Fake.me(fake)

    assert {:error, %Telixir.Error{type: :username_not_modified}} =
             Telixir.set_username(fake.client, "ana_rentals")

    # Someone else's name is taken; the account's old one is free again once it changes.
    Fake.user(fake, "@bo_homes")

    assert {:error, %Telixir.Error{type: :username_occupied}} =
             Telixir.set_username(fake.client, "bo_homes")

    assert {:ok, %Telixir.User{username: nil}} = Telixir.set_username(fake.client, nil)
    assert %{username: nil} = Fake.me(fake)

    assert {:error, %Telixir.Error{type: :username_not_modified}} =
             Telixir.set_username(fake.client, nil)
  end

  test "refusals" do
    fake = Fake.start()
    state = Server.state(fake.server)
    handle = &ProfileRequests.handle(&1, state)

    assert {{:error, 400, "USER_ID_INVALID"}, _state} =
             handle.(%{_: :"users.getFullUser", id: %{_: :inputUser, user_id: 999}})

    assert {{:error, 400, "USER_ID_INVALID"}, _state} =
             handle.(%{_: :"users.getFullUser", id: %{_: :inputUserEmpty}})

    assert {{:error, 400, "CHANNEL_INVALID"}, _state} =
             handle.(%{_: :"channels.getFullChannel", channel: %{channel_id: 999}})

    assert {{:error, 400, "FIRSTNAME_INVALID"}, _state} =
             handle.(%{_: :"account.updateProfile", first_name: ""})
  end
end
