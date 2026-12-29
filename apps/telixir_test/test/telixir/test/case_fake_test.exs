defmodule Telixir.Test.CaseFakeTest.Bot do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "/create"} = message, _state) do
    {:ok, _hint} = Telixir.reply(message, "Pick one below")
    rows = [[Telixir.Button.callback("House", "house"), Telixir.Button.callback("Skip", "skip")]]
    Telixir.reply(message, "Choose the type of property", buttons: rows)
  end

  def handle_message(%Telixir.Message{text: "/more"} = message, _state) do
    rows = [
      [Telixir.Button.callback("House", "house"), Telixir.Button.callback("Later", "later")]
    ]

    Telixir.reply(message, "More types", buttons: rows)
  end

  def handle_message(%Telixir.Message{text: "/keys"} = message, _state),
    do: Telixir.reply(message, "Sure?", buttons: [[Telixir.Button.text("Yes")]])

  def handle_message(%Telixir.Message{text: "silent"}, _state), do: :ok

  def handle_message(%Telixir.Message{media: %Telixir.Photo{}} = message, _state),
    do: Telixir.reply(message, "Got a photo: #{message.text}")

  def handle_message(
        %Telixir.Message{media: %Telixir.Document{file_name: name}} = message,
        _state
      ),
      do: Telixir.reply(message, "Got #{name}")

  def handle_message(%Telixir.Message{text: text} = message, _state),
    do: Telixir.reply(message, "Echo: #{text}")

  @impl Telixir.Handler
  def handle_callback(%Telixir.Callback{data: "house"} = callback, _state) do
    :ok = Telixir.answer(callback, "Saved")
    {:ok, _edited} = Telixir.edit_message(callback, "Type: house", buttons: [])
  end

  def handle_callback(%Telixir.Callback{data: "later"} = callback, _state),
    do: Telixir.answer(callback)

  def handle_callback(%Telixir.Callback{data: "skip"}, _state), do: :ok
end

defmodule Telixir.Test.CaseFakeTest do
  use Telixir.Test.Case,
    async: true,
    chat: "@listings_bot",
    reset: "/cancel",
    request_timeout: 1_000,
    fake: [handlers: [Telixir.Test.CaseFakeTest.Bot], as: "@ana"]

  alias Telixir.Test.Case
  alias Telixir.Test.Fake

  test "the live vocabulary, offline", %{chat: chat, fake: fake} do
    assert %Telixir.User{username: "listings_bot", bot?: true} = Fake.me(fake)
    send!(chat, "/create")
    reply = assert_reply(chat, "Choose the type", skip: 1)
    assert %Telixir.CallbackAnswer{text: "Saved"} = click!(reply, "House")
    assert %Telixir.CallbackAnswer{text: "Saved"} = assert_answer(chat, ~r/Sav/)
    assert %Telixir.Message{text: "Type: house"} = assert_edit(chat, "house", message: reply)

    send!(chat, "hello")
    assert_reply(chat, &(&1.text == "Echo: hello"))
    send!(chat, "silent")
    assert :ok = refute_reply(chat)
    assert :ok = refute_reply(chat, timeout: 10)

    send_photos!(chat, [{:binary, "p", "room.jpg"}], caption: "Living room")
    assert_reply(chat, "Got a photo: Living room")
    send_files!(chat, ["docs/plan.pdf", {:binary, "a", "data.csv"}])
    assert_reply(chat, "Got plan.pdf")
    assert_reply(chat, "Got data.csv")

    assert transcript(chat) =~ "Conversation with @listings_bot"
    assert transcript(chat) =~ ~s[← (answer "Saved")]
  end

  test "failures show the conversation", %{chat: chat} do
    send!(chat, "/create")

    first = assert_raise ExUnit.AssertionError, fn -> assert_reply(chat, "Choose") end
    assert first.message =~ ~s(within 1, got ["Pick one below")
    assert first.message =~ "→ /create"

    reply = assert_reply(chat, "Choose", skip: 1)

    skip = assert_raise ExUnit.AssertionError, fn -> click!(reply, "Skip", timeout: 50) end
    assert skip.message =~ ~s(pressing "Skip" failed: the bot didn't answer)

    land = assert_raise ExUnit.AssertionError, fn -> click!(reply, "Land") end
    assert land.message =~ ~s(pressing "Land" failed: Telixir.Test.Fake.click/4: no button "Land")

    answer = assert_raise ExUnit.AssertionError, fn -> assert_answer(chat, "Saved") end
    assert answer.message =~ ~s(expected a button press answered with "Saved")

    send!(chat, "again")

    answer_error =
      assert_raise ExUnit.AssertionError, fn -> refute_reply(chat, timeout: 5_000) end

    assert answer_error.message =~ ~s(expected nothing sent to "@ana", got ["Echo: again"])

    edit = assert_raise ExUnit.AssertionError, fn -> assert_edit(chat, "x", timeout: 20) end
    assert edit.message =~ ~s(expected a message edited in the chat with "@ana")
  end

  test "a reply that never comes fails with the transcript", %{chat: chat} do
    send!(chat, "silent")

    error =
      assert_raise ExUnit.AssertionError, fn -> assert_reply(chat, "Echo", timeout: 30) end

    assert error.message =~ ~s(expected a message sent to "@ana" matching "Echo", got nothing)
    assert error.message =~ "Conversation with @listings_bot, oldest first:"
    assert error.message =~ "→ silent"
  end

  test "live teardown hooks are refused on per-test fakes", %{chat: chat} do
    assert_raise ArgumentError, ~r/on_exit_chat requires a live chat/, fn ->
      Case.on_exit_chat(chat, fn _fresh -> :ok end)
    end
  end

  test "an unknown option raises, as it does live", %{chat: chat} do
    assert_raise ArgumentError, fn -> send!(chat, "hi", parse: :html) end
    assert_raise ArgumentError, fn -> send_photos!(chat, ["a.jpg"], spoilr: true) end
    assert_raise ArgumentError, fn -> send_files!(chat, ["a.pdf", "b.pdf"], spoilr: true) end
    assert_raise ArgumentError, fn -> assert_reply(chat, "Echo", timout: 30) end
    assert_raise ArgumentError, fn -> assert_edit(chat, "Echo", timout: 30) end
    assert_raise ArgumentError, fn -> refute_reply(chat, timout: 30) end
  end

  test "assert_answer: a string it contains, nil for no text", %{chat: chat} do
    send!(chat, "/more")
    more = assert_reply(chat, "More types")

    assert %Telixir.CallbackAnswer{text: nil} = click!(more, "Later")
    assert %Telixir.CallbackAnswer{text: nil} = assert_answer(chat, nil)
    assert %Telixir.CallbackAnswer{text: "Saved"} = click!(more, "House")
    assert_raise ArgumentError, ~r/got a function/, fn -> assert_answer(chat, & &1.text) end
    assert transcript(chat) =~ "Saved"
    assert %Telixir.CallbackAnswer{text: "Saved"} = assert_answer(chat, "Sav")
  end

  test "assert_answer takes the answers before its match too, oldest first", %{chat: chat} do
    send!(chat, "/more")
    more = assert_reply(chat, "More types")
    click!(more, "Later")
    click!(more, "House")

    assert %Telixir.CallbackAnswer{text: "Saved"} = assert_answer(chat, "Saved")
    error = assert_raise ExUnit.AssertionError, fn -> assert_answer(chat, nil) end
    assert error.message =~ "expected a button press answered with no text"
  end

  test "assert_edit with :message: another message's edit doesn't match", %{chat: chat} do
    send!(chat, "/create")
    hint = assert_reply(chat, "Pick one below")
    reply = assert_reply(chat, "Choose the type")
    click!(reply, "House")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_edit(chat, "house", message: hint, timeout: 30)
      end

    assert error.message =~ ~s(expected a message edited in the chat with "@ana")
    assert %Telixir.Message{text: "Type: house"} = assert_edit(chat, "house", message: reply.id)
  end

  test "click! on a reply-keyboard button sends its label", %{chat: chat} do
    send!(chat, "/keys")
    ask = assert_reply(chat, "Sure?")

    assert %Telixir.Message{text: "Yes", outgoing?: false} = click!(ask, "Yes")
    assert_reply(chat, "Echo: Yes")
    assert transcript(chat) =~ ~s[→ (pressed "Yes")]
    refute transcript(chat) =~ "(answer"
    assert_raise ExUnit.AssertionError, fn -> assert_answer(chat, nil) end
  end
end

defmodule Telixir.Test.CaseFakeIdTest do
  use Telixir.Test.Case,
    async: true,
    chat: 12_345,
    fake: [handlers: [Telixir.Test.CaseFakeTest.Bot]]

  alias Telixir.Test.Fake

  test "a chat given by id plays the fake's default bot, as @tester", %{chat: chat, fake: fake} do
    assert %Telixir.User{username: "test_bot", id: 100, bot?: true} = Fake.me(fake)
    assert %Telixir.Message{sender: %Telixir.User{username: "tester"}} = send!(chat, "hi")
    assert_reply(chat, "Echo: hi")
    assert transcript(chat) =~ "Conversation with chat 12345,"
  end
end
