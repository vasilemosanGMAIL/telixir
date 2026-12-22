defmodule Telixir.Test.EditFakeTest.Bot do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(message, _state), do: Telixir.reply(message, "Received: #{message.text}")

  @impl Telixir.Handler
  def handle_edit(message, _state), do: Telixir.reply(message, "Edited: #{message.text}")
end

defmodule Telixir.Test.EditFakeTest do
  use Telixir.Test.Case,
    async: true,
    chat: "@edit_bot",
    request_timeout: 1_000,
    fake: [handlers: [Telixir.Test.EditFakeTest.Bot], as: "@ana"]

  alias Telixir.Test.Chat
  alias Telixir.Test.Fake

  test "an outgoing edit keeps its id and reaches handle_edit, not handle_message", %{
    chat: chat,
    fake: fake
  } do
    message = send!(chat, "Price: 500 EUR")
    assert_reply(chat, "Received: Price: 500 EUR")
    edited = edit!(message, Telixir.Text.bold("Price: 600 EUR"))
    assert edited.id == message.id
    assert edited.text == "Price: 600 EUR"
    assert [%Telixir.Entity{type: :bold}] = edited.entities
    assert %DateTime{} = edited.edit_date
    assert_reply(chat, "Edited: Price: 600 EUR")
    assert Fake.edits(fake) == []
    assert transcript(chat) =~ "→ (edit ##{message.id})"

    data = Chat.export_transcript(chat, format: :map)
    assert Enum.map(data.events, & &1.type) == ["sent", "received", "sent_edit", "received"]
    assert Enum.at(data.events, 2).message_id == message.id
  end

  test "captions can be edited without replacing media", %{chat: chat} do
    [photo] = send_photos!(chat, [{:binary, "p", "room.jpg"}], caption: "Old caption")
    assert_reply(chat, "Received: Old caption")
    edited = edit!(photo, "New caption", timeout: 500)
    assert %Telixir.Photo{} = edited.media
    assert edited.id == photo.id
    assert_reply(chat, "Edited: New caption")
  end

  test "unchanged, unknown and invalid edits fail with their transcript", %{chat: chat} do
    sent = send!(chat, "same")
    assert_reply(chat, "Received: same")

    error = assert_raise ExUnit.AssertionError, fn -> edit!(sent, "same") end
    assert error.message =~ "MESSAGE_NOT_MODIFIED"
    assert error.message =~ "→ (edit ##{sent.id})"

    assert_raise ExUnit.AssertionError, ~r/not registered/, fn ->
      edit!(%{sent | id: -1}, "missing")
    end

    assert_raise ExUnit.AssertionError, ~r/HTML: unclosed/, fn ->
      edit!(sent, "<b>broken", parse_mode: :html)
    end

    assert_raise ArgumentError, fn -> edit!(sent, "new", typo: true) end
  end

  test "another sender and a bot reply cannot be edited", %{chat: chat, fake: fake} do
    other = Fake.deliver(fake, "@bea", "Bea's message")

    assert_raise ExUnit.AssertionError, ~r/outside the test's chat/, fn ->
      edit!(other, "wrong actor")
    end

    send!(chat, "hi")
    reply = assert_reply(chat, "Received: hi")

    assert_raise ExUnit.AssertionError, ~r/not registered/, fn -> edit!(reply, "not mine") end
    Chat.track(chat, [reply])

    assert_raise ExUnit.AssertionError, ~r/MESSAGE_AUTHOR_REQUIRED/, fn ->
      edit!(reply, "not mine")
    end
  end

  test "a fake edit verifies stored ownership and chat, not a supplied sender", %{
    fake: fake
  } do
    sent = Fake.deliver(fake, "@ana", "original")
    bea = Fake.user(fake, "@bea")

    assert {:error, %Telixir.Error{message: "MESSAGE_AUTHOR_REQUIRED"}} =
             Fake.edit(fake, sent, "changed", from: bea)

    forged = %{sent | sender: bea}

    assert {:error, %Telixir.Error{message: "MESSAGE_AUTHOR_REQUIRED"}} =
             Fake.edit(fake, forged, "changed")

    assert {:error, %Telixir.Error{type: :message_id_invalid}} =
             Fake.edit(fake, %{sent | chat_id: bea.id}, "wrong chat")

    assert {:error, %Telixir.Error{type: :invalid_data}} =
             Fake.edit(fake, %{sent | client: :another_client}, "wrong client")
  end

  test "a fake user can edit a delivered group message and a document caption", %{fake: fake} do
    group = Fake.group(fake, "Offers")
    sent = Fake.deliver(fake, "@ana", "old", chat: group)
    assert {:ok, edited} = Fake.edit(fake, sent, "new", parse_mode: :markdown)
    assert edited.chat_id == group.id
    assert edited.text == "new"

    file = Fake.deliver(fake, "@ana", {:document, "a.pdf"}, caption: "old")
    assert {:ok, captioned} = Fake.edit(fake, file, "new")
    assert %Telixir.Document{file_name: "a.pdf"} = captioned.media
  end

  test "a markup-only edit preserves formatting; plain replacement removes it", %{fake: fake} do
    original = Fake.deliver(fake, "@ana", "first")
    {:ok, formatted} = Fake.edit(fake, original, Telixir.Text.bold("formatted"))
    buttons = [[Telixir.Button.callback("Keep", "keep")]]
    {:ok, with_buttons} = Fake.edit(fake, formatted, nil, buttons: buttons)
    assert with_buttons.text == formatted.text
    assert with_buttons.entities == formatted.entities
    assert Telixir.Button.labels(with_buttons.buttons) == ["Keep"]
    {:ok, cleared} = Fake.edit(fake, with_buttons, nil, buttons: [])
    assert cleared.entities == formatted.entities
    assert cleared.buttons == []
    {:ok, plain} = Fake.edit(fake, cleared, "plain")
    assert plain.entities == []

    assert {:error, %Telixir.Error{type: :message_not_modified}} =
             Fake.edit(fake, cleared, "plain")

    assert_raise ArgumentError, fn -> Fake.edit(fake, plain, nil) end
  end

  test "markup-only edits through the client preserve wire-decoded entities", %{fake: fake} do
    buttons = [[Telixir.Button.callback("Keep", "keep")]]

    {:ok, original} =
      Telixir.send_message(fake.client, "@ana", Telixir.Text.bold("formatted"), buttons: buttons)

    {:ok, edited} = Telixir.edit_message(original, nil, buttons: [])
    assert edited.text == original.text
    assert edited.entities == original.entities
    assert edited.buttons == []
    {:ok, plain} = Telixir.edit_message(edited, "plain")
    assert plain.entities == []
  end

  test "a rejected edit leaves content and formatting unchanged", %{fake: fake} do
    original = Fake.deliver(fake, "@ana", "first")
    {:ok, formatted} = Fake.edit(fake, original, Telixir.Text.bold("formatted"))

    assert {:error, %Telixir.Error{}} = Fake.edit(fake, formatted, "intrusion", from: "@bea")
    {:ok, [stored]} = Telixir.get_messages(fake.client, "@ana", [formatted.id])
    assert stored.text == formatted.text
    assert stored.entities == formatted.entities
    assert Fake.edits(fake) == []
  end

  test "editing without a current chat gives a clear error", %{chat: chat} do
    sent = send!(chat, "first")
    Process.delete(Chat)

    assert_raise ArgumentError, ~r/requires a current Telixir.Test.Chat/, fn ->
      edit!(sent, "new")
    end
  end
end
