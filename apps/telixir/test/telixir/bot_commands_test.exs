defmodule Telixir.BotCommandsTest do
  # The bot's command menu, against FakeTelegram over TCP: the requests built for each scope
  # and language, the answers, and the checks made before anything is sent.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.FakeServer

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @group -1_000_000_000_005

  setup do
    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: @me, password: nil}},
        directory: [
          FakeTelegram.directory_user(@me, first_name: "Me"),
          FakeTelegram.directory_user(@ana, username: "ana", first_name: "Ana"),
          FakeTelegram.directory_channel(5,
            username: "listings",
            title: "Listings",
            megagroup: true,
            broadcast: false
          )
        ]
      )

    name = {:bot_commands_test, make_ref()}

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

  test "sets a menu for everyone, dropping a leading slash", %{client: client, fake: fake} do
    FakeTelegram.fail(fake.state, :"bots.setBotCommands", [{:answer, true}])
    assert :ok = Telixir.set_commands(client, [{"/start", "Start over"}, {"offer", "Find homes"}])

    assert %{scope: %{_: :botCommandScopeDefault}, lang_code: "", commands: commands} =
             request(fake, :"bots.setBotCommands")

    assert for(%{command: c, description: d} <- commands, do: {c, d}) ==
             [{"start", "Start over"}, {"offer", "Find homes"}]
  end

  test "names each scope as Telegram does", %{client: client, fake: fake} do
    scopes = [
      {:private_chats, %{_: :botCommandScopeUsers}},
      {:group_chats, %{_: :botCommandScopeChats}},
      {:group_admins, %{_: :botCommandScopeChatAdmins}},
      {{:chat, "@listings"}, %{_: :botCommandScopePeer, peer: %{_: :inputPeerChannel}}},
      {{:chat_admins, @group}, %{_: :botCommandScopePeerAdmins, peer: %{channel_id: 5}}},
      {{:chat_member, "@listings", "@ana"},
       %{_: :botCommandScopePeerUser, user_id: %{_: :inputUser, user_id: @ana}}}
    ]

    for {scope, expected} <- scopes do
      FakeTelegram.fail(fake.state, :"bots.resetBotCommands", [{:answer, true}])
      assert :ok = Telixir.delete_commands(client, scope: scope, lang: "nl")
      assert %{scope: sent, lang_code: "nl"} = request(fake, :"bots.resetBotCommands")
      assert matches?(sent, expected), inspect({scope, sent})
    end
  end

  test "reads a menu back as pairs", %{client: client, fake: fake} do
    menu = [%{_: :botCommand, command: "start", description: "Start over"}]
    FakeTelegram.fail(fake.state, :"bots.getBotCommands", [{:answer, menu}, {:answer, []}])

    assert Telixir.get_commands!(client) == [{"start", "Start over"}]
    assert Telixir.get_commands!(client, scope: :group_chats) == []
  end

  test "Telegram's refusals come back as Telixir.Error", %{client: client, fake: fake} do
    FakeTelegram.fail(fake.state, :"bots.setBotCommands", [{400, "USER_BOT_REQUIRED"}])

    assert {:error, %Telixir.Error{message: "USER_BOT_REQUIRED"}} =
             Telixir.set_commands(client, [{"start", "Start"}])

    assert {:error, %Telixir.Error{type: :username_not_occupied}} =
             Telixir.get_commands(client, scope: {:chat, "@no_such_group"})

    assert_raise Telixir.Error, fn ->
      Telixir.set_commands!(client, [{"start", "Start"}], scope: {:chat, 404})
    end

    assert_raise Telixir.Error, fn -> Telixir.delete_commands!(client, scope: {:chat, 404}) end
  end

  test "checks commands and options before sending", %{client: client} do
    bad = [
      {[{"Start", "x"}], [], ~r/lowercase/},
      {[{"start", ""}], [], ~r/1 to 256/},
      {[{"start", String.duplicate("x", 257)}], [], ~r/1 to 256/},
      {[{"start"}], [], ~r/expects \{command, description\}/},
      {:start, [], ~r/a list of/},
      {List.duplicate({"a", "b"}, 101), [], ~r/at most 100/},
      {[], [lang: "dutch"], ~r/two-letter/},
      {[], [lang: :nl], ~r/two-letter/},
      {[], [scope: :everyone], ~r/not a command scope/}
    ]

    for {commands, opts, message} <- bad do
      assert_raise ArgumentError, message, fn -> Telixir.set_commands(client, commands, opts) end
    end
  end

  defp request(fake, method) do
    requests = for {^method, request} <- FakeTelegram.requests(fake), do: request
    List.last(requests)
  end

  # Whether `actual` has every key of `expected`, nested maps compared the same way.
  defp matches?(actual, expected) do
    Enum.all?(expected, fn
      {key, %{} = nested} -> is_map(actual[key]) and matches?(actual[key], nested)
      {key, value} -> actual[key] == value
    end)
  end
end
