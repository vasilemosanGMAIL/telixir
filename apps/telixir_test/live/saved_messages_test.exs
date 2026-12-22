defmodule LiveSuite.SavedMessagesTest do
  # Against real Telegram, in your own Saved Messages: nobody else is messaged. Paced at one
  # send a second. Each test's messages are deleted after it (cleanup: true).
  use Telixir.Test.Case,
    async: false,
    chat: "me",
    account: :live,
    pace: 1_000,
    timeout: 30_000,
    cleanup: true

  alias Telixir.Test.Chat

  import Telixir.Text, only: :sigils

  alias LiveSuite.PNG

  test "formatting survives Telegram, emoji offsets included", %{chat: chat} do
    name = "snake_case_👍"

    text =
      ~m"**Live check** 🏠 __#{name}__ `x_y` [docs](https://core.telegram.org/api) ||spoiler||"

    message = send!(chat, text)
    assert message.text == text.text
    assert message.entities == text.entities

    # Back to markup and parsed again: the same message.
    markdown = Telixir.Text.to_markdown(message)
    assert Telixir.Text.markdown!(markdown) == text
  end

  test "a photo, an album of photos, a document", %{chat: chat} do
    photo = {:binary, PNG.gradient(320, 240), "gradient.png"}

    assert [%Telixir.Message{media: %Telixir.Photo{width: width, height: height}} = sent] =
             send_photos!(chat, [photo], caption: "Live check: a photo")

    assert {width, height} == {320, 240}
    # Telegram stores photos as JPEG.
    assert <<0xFF, 0xD8, _jpeg::binary>> = Telixir.download!(sent)

    album = for seed <- 1..3, do: {:binary, PNG.gradient(320, 240, seed), "#{seed}.png"}
    assert [first | rest] = send_photos!(chat, album, caption: ~m"**Live check**: an album")
    assert first.album_id != nil
    assert Enum.all?(rest, &(&1.album_id == first.album_id))
    assert first.entities != []

    notes = {:binary, "Live check: a document\n", "notes.txt"}

    assert [%Telixir.Message{media: %Telixir.Document{file_name: "notes.txt", size: 23}} = file] =
             send_files!(chat, [notes])

    assert Telixir.download!(file) == "Live check: a document\n"
  end

  test "a file over 10 MB goes in big parts, and comes back the same", %{chat: chat} do
    data = :crypto.strong_rand_bytes(10 * 1024 * 1024 + 1)

    assert [%Telixir.Message{media: %Telixir.Document{size: size}} = sent] =
             send_files!(chat, [{:binary, data, "big.bin"}],
               caption: "Live check: 10 MB + 1 byte"
             )

    assert size == byte_size(data)
    # 21 parts of 512 KB, 4 at a time, from the DC that stores the file.
    assert Telixir.download!(sent, timeout: 120_000) == data
  end

  test "edits and replies on your own messages", %{chat: chat} do
    original = send!(chat, "Live check: original")

    assert {:ok, %Telixir.Message{} = edited} = Telixir.edit_message(original, ~m"Live check: **edited**")
    assert edited.id == original.id
    assert edited.text == "Live check: edited"
    assert edited.edit_date != nil

    assert {:ok, %Telixir.Message{} = reply} = Telixir.reply(edited, "Live check: a reply")
    assert reply.reply_to_id == original.id
    # Sent outside the helpers: noted for the cleanup.
    :ok = Chat.track(chat, [reply])
  end

  test "deleting messages, by message and by id", %{chat: chat} do
    one = send!(chat, "Live check: delete me")
    two = send!(chat, "Live check: delete me too")
    client = chat.conversation.client

    assert {:ok, 2} = Telixir.delete_messages(client, "me", [one, two.id])
    # Already gone: nothing more to delete.
    assert {:ok, 0} = Telixir.delete_messages(client, "me", [one.id])
  end

  test "forwarding, pinning and unpinning, marking as read", %{chat: chat} do
    client = chat.conversation.client
    original = send!(chat, "Live check: forward me")

    assert {:ok, [copy]} = Telixir.forward_messages(client, "me", [original], silent: true)
    :ok = Chat.track(chat, [copy])
    assert copy.text == original.text
    # Your own message forwarded to yourself: Telegram adds no "Forwarded from" header.
    assert copy.forwarded_from == nil

    # A channel's post does get one, naming the channel (Bot API style id).
    [post] = client |> Telixir.stream_messages("@telegram", limit: 1) |> Enum.to_list()
    assert {:ok, [forwarded]} = Telixir.forward_messages(client, "me", [post], silent: true)
    :ok = Chat.track(chat, [forwarded])
    assert %{id: channel_id, date: %DateTime{}} = forwarded.forwarded_from
    assert channel_id == post.chat_id

    assert Telixir.pin_message(copy, silent: true) == :ok
    assert {:ok, [%Telixir.Message{pinned?: true}]} = Telixir.get_messages(client, "me", [copy.id])
    assert Telixir.unpin_message(copy) == :ok
    assert {:ok, [%Telixir.Message{pinned?: false}]} = Telixir.get_messages(client, "me", [copy.id])

    assert Telixir.mark_read(client, "me") == :ok

    # Pinning can leave a "pinned a message" notice: noted for the cleanup too.
    notices =
      client
      |> Telixir.stream_messages("me", limit: 5)
      |> Enum.filter(&match?(%{action: %{_: :messageActionPinMessage}}, &1))

    :ok = Chat.track(chat, notices)
  end

  test "bad markup never reaches Telegram", %{chat: chat} do
    client = chat.conversation.client

    assert {:error, %Telixir.Error{type: :invalid_markup}} =
             Telixir.send_message(client, "me", "**unclosed", parse_mode: :markdown)
  end
end
