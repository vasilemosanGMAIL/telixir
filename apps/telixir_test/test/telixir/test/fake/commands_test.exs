defmodule Telixir.Test.Fake.CommandsTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake
  alias Telixir.Test.Fake.Commands
  alias Telixir.Test.Fake.Server

  test "the menus a bot sets are kept by scope and language" do
    fake = Fake.start()
    group = Fake.supergroup(fake, "Listings")
    menu = [{"start", "Start over"}, {"offer", "Find homes"}]

    assert :ok = Telixir.set_commands(fake.client, menu)
    assert :ok = Telixir.set_commands(fake.client, [{"start", "Opnieuw"}], lang: "nl")
    assert :ok = Telixir.set_commands(fake.client, [{"ban", "Ban"}], scope: {:chat_admins, group})
    ana = Fake.user(fake, "@ana")

    assert :ok =
             Telixir.set_commands(fake.client, [{"vip", "VIP"}],
               scope: {:chat_member, group, ana}
             )

    assert :ok = Telixir.set_commands(fake.client, [{"hi", "Hi"}], scope: {:chat, ana})

    assert Fake.commands(fake) == menu
    assert Fake.commands(fake, lang: "nl") == [{"start", "Opnieuw"}]
    assert Fake.commands(fake, scope: {:chat_admins, group}) == [{"ban", "Ban"}]
    assert Fake.commands(fake, scope: {:chat_member, group, "@ana"}) == [{"vip", "VIP"}]
    assert Fake.commands(fake, scope: {:chat, "@ana"}) == [{"hi", "Hi"}]
    assert Fake.commands(fake, scope: :group_chats) == []

    # Read back for exactly a scope, as Telegram does.
    assert Telixir.get_commands!(fake.client) == menu
    assert Telixir.get_commands!(fake.client, scope: {:chat, group}) == []

    assert :ok = Telixir.delete_commands(fake.client, lang: "nl")
    assert Fake.commands(fake, lang: "nl") == []
    assert Fake.commands(fake) == menu
  end

  test "the wide scopes, and the account's own chat" do
    fake = Fake.start()

    assert :ok = Telixir.set_commands(fake.client, [{"me", "Me"}], scope: {:chat, "me"})
    assert Fake.commands(fake, scope: {:chat, Fake.me(fake)}) == [{"me", "Me"}]
    assert :ok = Telixir.set_commands(fake.client, [{"a", "b"}], scope: :private_chats)
    assert :ok = Telixir.set_commands(fake.client, [{"a", "b"}], scope: :group_admins)
    assert Fake.commands(fake, scope: :private_chats) == [{"a", "b"}]
    assert :ok = Telixir.set_commands(fake.client, [{"g", "Groups"}], scope: :group_chats)
    assert Fake.commands(fake, scope: :group_chats) == [{"g", "Groups"}]
    assert Fake.commands(fake, scope: :group_admins) == [{"a", "b"}]
  end

  test "a basic group, and a member named by the account itself" do
    fake = Fake.start()
    family = Fake.group(fake, "Family")

    assert :ok = Telixir.set_commands(fake.client, [{"f", "Family"}], scope: {:chat, family})

    assert :ok =
             Telixir.set_commands(fake.client, [{"s", "Self"}],
               scope: {:chat_member, family, "me"}
             )

    assert Fake.commands(fake, scope: {:chat, {:group, "Family"}}) == [{"f", "Family"}]
    assert Fake.commands(fake, scope: {:chat_member, family, Fake.me(fake)}) == [{"s", "Self"}]
  end

  test "a scope naming a chat the fake doesn't know is refused" do
    fake = Fake.start()
    state = Server.state(fake.server)
    unknown = %{_: :inputPeerChat, chat_id: 999}

    for scope <- [
          %{_: :botCommandScopePeer, peer: unknown},
          %{
            _: :botCommandScopePeerUser,
            peer: %{_: :inputPeerSelf},
            user_id: %{_: :inputUser, user_id: 999}
          },
          %{_: :botCommandScopePeer, peer: %{_: :inputPeerChannel, channel_id: 999}},
          %{_: :botCommandScopePeer, peer: %{_: :inputPeerEmpty}},
          %{
            _: :botCommandScopePeerUser,
            peer: %{_: :inputPeerSelf},
            user_id: %{_: :inputUserEmpty}
          },
          %{_: :botCommandScopeUnknown}
        ] do
      request = %{_: :"bots.getBotCommands", scope: scope, lang_code: ""}

      assert {{:error, 400, "PEER_ID_INVALID"}, ^state} =
               Commands.handle(request, state)
    end
  end

  test "a user account can't set a menu, as on Telegram" do
    fake = Fake.start(me: [bot?: false])

    assert {:error, %Telixir.Error{message: "USER_BOT_REQUIRED"}} =
             Telixir.set_commands(fake.client, [{"start", "Start"}])
  end
end
