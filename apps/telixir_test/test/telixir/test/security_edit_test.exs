defmodule Telixir.Test.SecurityEditTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Actions
  alias Telixir.Test.Chat
  alias Telixir.Test.Fake

  test "a bot cannot edit the user's message through the RPC path" do
    fake = Fake.start(users: ["@ana"])
    incoming = Fake.deliver(fake, "@ana", "Original user message")
    {:ok, _ana} = Telixir.get_chat(fake.client, "@ana")

    assert {:error, %Telixir.Error{message: "MESSAGE_AUTHOR_REQUIRED"}} =
             Telixir.edit_message(incoming, "unauthorized change")

    {:ok, [stored]} = Telixir.get_messages(fake.client, "@ana", [incoming.id])
    assert stored.text == incoming.text
    assert Fake.edits(fake) == []
  end

  test "a bot's own message can only be edited through its stored chat" do
    fake = Fake.start(users: ["@ana", "@bea"])
    {:ok, own} = Telixir.send_message(fake.client, "@ana", "Original")
    {:ok, bea} = Telixir.get_chat(fake.client, "@bea")
    forged = %{own | chat_id: bea.id}

    assert {:error, %Telixir.Error{type: :message_id_invalid}} =
             Telixir.edit_message(forged, "wrong chat")

    assert Fake.edits(fake) == []
    {:ok, edited} = Telixir.edit_message(own, "Allowed")
    assert edited.text == "Allowed"
    assert [%Telixir.Message{id: id}] = Fake.edits(fake)
    assert id == own.id
  end

  test "unregistered incoming messages require explicit adoption by the fake chat" do
    fake = Fake.start(users: ["@ana"])
    previous = Fake.deliver(fake, "@ana", "From an earlier run")
    {:ok, chat} = Chat.open_fake(fake, "@ana", [])
    on_exit(fn -> Chat.close(chat) end)
    refute Chat.tracked?(chat, previous)

    assert_raise ExUnit.AssertionError, ~r/not registered/, fn ->
      Actions.edit!(previous, "implicit adoption")
    end

    refute previous.id in Chat.message_ids(chat)
    Chat.track(chat, [previous])
    assert Chat.tracked?(chat, previous)

    assert %Telixir.Message{text: "Explicit adoption"} =
             Actions.edit!(previous, "Explicit adoption")
  end
end
