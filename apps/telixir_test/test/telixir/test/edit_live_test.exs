defmodule Telixir.Test.EditLiveTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 50,
    request_timeout: 250

  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup
  alias Telixir.Test.Suite

  test "a live edit returns the message and is paced and tracked", %{chat: chat} do
    sent = send!(chat, "original")
    assert_reply(chat, "Echo: original")
    before = Chat.message_ids(chat)
    # The first response's latency counts toward pacing, so measure the pair of edits.
    started = System.monotonic_time(:millisecond)
    assert %Telixir.Message{text: "changed"} = edited = edit!(sent, "changed")
    assert %Telixir.Message{text: "changed again"} = edit!(edited, "changed again")
    assert System.monotonic_time(:millisecond) - started >= chat.pace
    assert edited.id == sent.id
    after_edits = Chat.message_ids(chat)
    assert length(after_edits) == length(before) + 2
    assert transcript(chat) =~ "→ (edit ##{sent.id})"
  end

  test "request deadline is inherited, and can be overridden", %{chat: chat} do
    fake = Suite.get(:agent)
    sent = send!(chat, "first")
    assert_reply(chat, "Echo: first")
    FakeTelegram.fail(fake.state, :"messages.editMessage", [{420, "FLOOD_WAIT_1"}])

    assert_raise ExUnit.AssertionError, ~r/FLOOD_WAIT_1/, fn -> edit!(sent, "short") end

    FakeTelegram.fail(fake.state, :"messages.editMessage", [{420, "FLOOD_WAIT_1"}])
    assert %Telixir.Message{text: "long"} = edit!(sent, "long", timeout: 2_000)
  end

  test "a closed conversation cannot send an edit", %{chat: chat} do
    sent = send!(chat, "first")
    assert_reply(chat, "Echo: first")
    :ok = Telixir.Conversation.close(chat.conversation)
    fake = Suite.get(:agent)
    before = FakeTelegram.requests(fake)

    assert_raise ExUnit.AssertionError, ~r/conversation has ended/, fn ->
      edit!(sent, "must not be sent")
    end

    assert FakeTelegram.requests(fake) == before
  end

  test "bot replies, other chats and other clients are refused before a request", %{
    chat: chat
  } do
    sent = send!(chat, "first")
    reply = assert_reply(chat, "Echo: first")
    fake = Suite.get(:agent)
    before = FakeTelegram.requests(fake)

    assert_raise ExUnit.AssertionError, ~r/not sent by the test account/, fn ->
      edit!(reply, "not mine")
    end

    for other <- [%{sent | chat_id: -1}, %{sent | client: :other}] do
      assert_raise ExUnit.AssertionError, ~r/outside the test's chat/, fn ->
        edit!(other, "not here")
      end
    end

    assert FakeTelegram.requests(fake) == before
  end

  test "untracked account messages stay outside editing and cleanup until adopted", %{chat: chat} do
    fake = Suite.get(:agent)
    {:ok, previous} = Telixir.send_message(chat.conversation.client, "@listings_bot", "silent")
    before = FakeTelegram.requests(fake)

    assert_raise ExUnit.AssertionError, ~r/not registered/, fn ->
      edit!(previous, "unwanted change")
    end

    assert FakeTelegram.requests(fake) == before
    refute Chat.tracked?(chat, previous)
    refute previous.id in Chat.message_ids(chat)
    Cleanup.run(chat)
    before_adoption = FakeTelegram.deleted(fake)
    refute Enum.any?(before_adoption, &(previous.id in &1.id))

    Chat.track(chat, [previous])
    assert Chat.tracked?(chat, previous)
    assert %Telixir.Message{text: "Adopted"} = edit!(previous, "Adopted")
    Cleanup.run(chat)
    after_adoption = FakeTelegram.deleted(fake)
    assert Enum.any?(after_adoption, &(previous.id in &1.id))
  end
end
