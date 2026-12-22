defmodule LiveSuite.BotFatherTest do
  # Against Telegram's own @BotFather, with read-only commands only (/help, /mybots, an
  # unknown command): nothing is created or changed; a reaction is set, then taken off. Paced
  # at one send every 2 s. Each test's messages are deleted from the chat after it
  # (cleanup: true).
  use Telixir.Test.Case,
    async: false,
    chat: "@BotFather",
    account: :live,
    reset: "/cancel",
    pace: 2_000,
    timeout: 20_000,
    cleanup: true

  test "help lists the commands, as entities", %{chat: chat} do
    send!(chat, "/help")
    reply = assert_reply(chat, ~r{/newbot})
    assert Enum.any?(reply.entities, &(&1.type == :bot_command))
  end

  test "my bots: buttons when you have bots, and pressing one", %{chat: chat} do
    send!(chat, "/mybots")
    reply = assert_reply(chat, fn _any -> true end)

    case List.flatten(reply.buttons) do
      [] ->
        # No bots on this account: BotFather says so, without buttons.
        assert reply.text =~ ~r/bot/i

      [first | _rest] ->
        assert first.type == :callback
        assert %Telixir.CallbackAnswer{} = click!(reply, first)
        # BotFather answers a press by editing its message.
        assert %Telixir.Message{} = assert_edit(chat, fn _any -> true end, message: reply.id)
    end
  end

  test "a reaction, set and taken off; typing; marking the chat as read", %{chat: chat} do
    client = chat.conversation.client
    send!(chat, "/help")
    reply = assert_reply(chat, ~r{/newbot})

    assert Telixir.react(reply, "👍") == :ok
    assert {:ok, [reacted]} = Telixir.get_messages(client, "@BotFather", [reply.id])
    assert [%{reaction: "👍", chosen?: true}] = reacted.reactions

    assert Telixir.react(reply, nil) == :ok
    assert {:ok, [%Telixir.Message{reactions: []}]} = Telixir.get_messages(client, "@BotFather", [reply.id])

    assert {:ok, :done} = Telixir.typing(client, "@BotFather", fn -> :done end)
    assert Telixir.send_action(client, "@BotFather", :choose_sticker) == :ok
    assert Telixir.send_action(client, "@BotFather", :cancel) == :ok
    assert Telixir.mark_read(client, "@BotFather") == :ok
  end

  test "an unknown command still gets an answer", %{chat: chat} do
    send!(chat, "/not_a_command")
    assert %Telixir.Message{} = assert_reply(chat, fn _any -> true end)
  end
end
