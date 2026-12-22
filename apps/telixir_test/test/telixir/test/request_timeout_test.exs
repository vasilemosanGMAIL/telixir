defmodule Telixir.Test.RequestTimeoutTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 0,
    timeout: 2_000,
    request_timeout: 250

  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup
  alias Telixir.Test.Suite

  test "request timeout is separate from reply waits and explicit options win", %{chat: chat} do
    assert chat.timeout == 2_000
    assert chat.conversation.timeout == 250
    assert Chat.request_options(chat, silent: true) == [timeout: 250, silent: true]
    assert Chat.request_options(chat, timeout: 1_500) == [timeout: 1_500]
    assert Chat.request_options(%{chat | request_timeout: nil}, silent: true) == [silent: true]
  end

  test "text requests inherit the deadline; an explicit longer deadline permits retry", %{
    chat: chat
  } do
    fake = Suite.get(:agent)
    FakeTelegram.fail(fake.state, :"messages.sendMessage", [{420, "FLOOD_WAIT_1"}])
    assert_raise ExUnit.AssertionError, ~r/FLOOD_WAIT_1/, fn -> send!(chat, "short") end

    FakeTelegram.fail(fake.state, :"messages.sendMessage", [{420, "FLOOD_WAIT_1"}])
    assert %Telixir.Message{} = send!(chat, "longer", timeout: 2_000)
    assert_reply(chat, "Echo: longer")
  end

  test "media requests and albums inherit the deadline", %{chat: chat} do
    fake = Suite.get(:agent)
    file = {:binary, "test file", "room.jpg"}

    for {send, method} <- [
          {fn -> send_photos!(chat, [file]) end, :"upload.saveFilePart"},
          {fn -> send_files!(chat, [file]) end, :"messages.sendMedia"},
          {fn -> send_photos!(chat, [file, file]) end, :"messages.sendMultiMedia"}
        ] do
      FakeTelegram.fail(fake.state, method, [{420, "FLOOD_WAIT_1"}])
      assert_raise ExUnit.AssertionError, ~r/FLOOD_WAIT_1/, send
    end
  end

  test "button presses, reset and direct edits use the request deadline", %{chat: chat} do
    fake = Suite.get(:agent)
    message = send!(chat, "/create")
    reply = assert_reply(chat, "Choose the type")
    FakeTelegram.fail(fake.state, :"messages.getBotCallbackAnswer", [{420, "FLOOD_WAIT_1"}])
    assert_raise ExUnit.AssertionError, ~r/FLOOD_WAIT_1/, fn -> click!(reply, "House") end

    FakeTelegram.fail(fake.state, :"messages.sendMessage", [{420, "FLOOD_WAIT_1"}])

    assert_raise ExUnit.AssertionError, ~r/reset command failed: FLOOD_WAIT_1/, fn ->
      Chat.reset(chat, "/cancel")
    end

    FakeTelegram.fail(fake.state, :"messages.editMessage", [{420, "FLOOD_WAIT_1"}])
    opts = Chat.request_options(chat)

    assert {:error, %Telixir.Error{type: :flood_wait}} =
             Telixir.edit_message(message, "changed", opts)
  end

  test "message cleanup uses the request deadline", %{chat: chat} do
    fake = Suite.get(:agent)
    send!(chat, "delete me")
    assert_reply(chat, "Echo: delete me")
    FakeTelegram.fail(fake.state, :"messages.deleteMessages", [{420, "FLOOD_WAIT_1"}])
    log = ExUnit.CaptureLog.capture_log(fn -> Cleanup.run(chat) end)
    assert log =~ "FLOOD_WAIT_1"
  end

  test "bad timing and unknown chat options are rejected before opening", %{
    telixir_client: client
  } do
    invalid = [[pace: -1], [timeout: 0], [request_timeout: nil], [request_timeout: :infinity]]

    for opts <- invalid do
      assert_raise ArgumentError, fn -> Chat.open(client, "@listings_bot", opts) end
    end

    assert_raise ArgumentError, fn -> Chat.open(client, "@listings_bot", timout: 1) end
  end
end
