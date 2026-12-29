defmodule Telixir.Test.Fake.DeliveriesTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake
  alias Telixir.Test.Fake.Server

  # Tells the test what arrived, in order, and answers "/ping".
  defmodule Recorder do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: "/ping"} = message, _test),
      do: Telixir.reply(message, "pong")

    def handle_message(%Telixir.Message{} = message, test),
      do: send(test, {:arrived, message.id, message.text, message.album_id})

    @impl Telixir.Handler
    def handle_edit(%Telixir.Message{} = message, test),
      do: send(test, {:edited, message.id, message.text})
  end

  # The bug this exists for: a bot that judges an album by the first photo that arrives.
  defmodule HastyBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: ""} = message, _state),
      do: Telixir.reply(message, "Rejected: no description")

    def handle_message(%Telixir.Message{} = message, _state),
      do: Telixir.reply(message, "Saved: #{message.text}")
  end

  setup do
    %{fake: Fake.start(handlers: [{Recorder, arg: self()}])}
  end

  describe "deliver_album/4" do
    test "each file is a message, all with one album_id, in order", %{fake: fake} do
      [first, second, third] =
        Fake.deliver_album(fake, "@ana", [:photo, :photo, {:photo, caption: "The garden"}],
          caption: "3 rooms"
        )

      assert %Telixir.Photo{} = first.media
      assert first.media.id != second.media.id
      assert [first.text, second.text, third.text] == ["3 rooms", "", "The garden"]
      assert is_integer(first.album_id)
      assert Enum.uniq([first.album_id, second.album_id, third.album_id]) == [first.album_id]
      assert first.id < second.id and second.id < third.id

      for message <- [first, second, third],
          do: assert(next_arrival() == {message.id, message.text, first.album_id})
    end

    test "documents, a reply, and the first one's own caption", %{fake: fake} do
      sent = Fake.deliver(fake, "@ana", "Plans?")
      items = [{{:document, "a.pdf"}, caption: "Ground"}, {:document, "b.pdf"}]
      [first, second] = Fake.deliver_album(fake, "@ana", items, caption: "All", reply_to: sent)

      assert %Telixir.Document{file_name: "a.pdf"} = first.media
      assert %Telixir.Document{file_name: "b.pdf"} = second.media
      assert {first.text, second.text} == {"Ground", ""}
      assert first.reply_to_id == sent.id and second.reply_to_id == sent.id
    end

    test "two albums, and a single photo, don't share an album_id", %{fake: fake} do
      [one, _two] = Fake.deliver_album(fake, "@ana", [:photo, :photo])
      [other, _two] = Fake.deliver_album(fake, "@ana", [:photo, :photo])
      assert one.album_id != other.album_id
      assert Fake.deliver(fake, "@ana", :photo).album_id == nil
    end

    test "2 to 10 files of one kind, with known options", %{fake: fake} do
      photos = fn count -> List.duplicate(:photo, count) end
      assert length(Fake.deliver_album(fake, "@ana", photos.(10))) == 10

      for {items, reason} <- [
            {[], ~r/2 to 10 files, got 0/},
            {photos.(1), ~r/2 to 10 files, got 1/},
            {photos.(11), ~r/2 to 10 files, got 11/},
            {[:photo, {:document, "a.pdf"}], ~r/doesn't mix photos and documents/},
            {[:photo, "text"], ~r/an album item is :photo/},
            {[:photo, {{:photo, caption: "a"}, caption: "b"}], ~r/an album item is :photo/},
            {[:photo, {:photo, title: "x"}], ~r/title/}
          ] do
        assert_raise ArgumentError, reason, fn -> Fake.deliver_album(fake, "@ana", items) end
      end

      assert_raise ArgumentError, ~r/hidden/, fn ->
        Fake.deliver_album(fake, "@ana", photos.(2), hidden: true)
      end
    end
  end

  describe "hold and release" do
    test "nothing arrives until it's released, in the order the test chooses", %{fake: fake} do
      [with_text, plain] = album = hold_album(fake)
      refute_receive {:arrived, _id, _text, _album}

      assert :ok = Fake.release(fake, plain)
      assert next_arrival() == {plain.id, "", plain.album_id}
      refute_receive {:arrived, _id, _text, _album}

      assert :ok = Fake.release(fake, with_text)
      assert next_arrival() == {with_text.id, "3 rooms", plain.album_id}
      assert with_text.id < plain.id

      assert MapSet.size(Server.state(fake.server).held) == 0
      assert length(album) == 2
    end

    test "a list is released in its order", %{fake: fake} do
      [first, second, third] =
        Fake.deliver_album(fake, "@ana", List.duplicate(:photo, 3), hold: true)

      assert :ok = Fake.release(fake, [third, first, second])
      ids = for _message <- 1..3, do: elem(next_arrival(), 0)
      assert ids == [third.id, first.id, second.id]
    end

    test "the chat goes on while messages are held", %{fake: fake} do
      held = Fake.deliver(fake, "@ana", "late", hold: true)
      Fake.deliver(fake, "@ana", "/ping")
      pong = Fake.assert_sent(fake, "@ana", "pong")
      assert pong.id > held.id

      # The client's own requests and the test's pushes keep one count of updates.
      assert {:ok, _edited} = Telixir.edit_message(pong, "pong!")
      after_it = Fake.deliver(fake, "@bob", "hello")
      assert next_arrival() == {after_it.id, "hello", nil}

      assert :ok = Fake.release(fake, held)
      assert next_arrival() == {held.id, "late", nil}
      Fake.deliver(fake, "@ana", "/ping")
      Fake.assert_sent(fake, "@ana", "pong")
    end

    test "in groups too", %{fake: fake} do
      for group <- [Fake.group(fake, "Basic"), Fake.supergroup(fake, "Super")] do
        [first, second] =
          Fake.deliver_album(fake, "@ana", [:photo, :photo], chat: group, hold: true)

        assert first.chat_id == group.id
        assert :ok = Fake.release(fake, second)
        assert :ok = Fake.release(fake, first)
        assert elem(next_arrival(), 0) == second.id
        assert elem(next_arrival(), 0) == first.id
      end
    end

    test "a message edited while held arrives with its new text", %{fake: fake} do
      held = Fake.deliver(fake, "@ana", "Price: 500", hold: true)
      assert {:ok, _edited} = Fake.edit(fake, held, "Price: 600")
      id = held.id
      assert_receive {:edited, ^id, "Price: 600"}
      assert :ok = Fake.release(fake, held)
      assert next_arrival() == {id, "Price: 600", nil}
    end

    test "only held messages, all or none", %{fake: fake} do
      delivered = Fake.deliver(fake, "@ana", "now")
      assert next_arrival() == {delivered.id, "now", nil}
      held = Fake.deliver(fake, "@ana", "later", hold: true)

      assert_raise ArgumentError, ~r/message #{delivered.id} isn't held/, fn ->
        Fake.release(fake, [held, delivered])
      end

      refute_receive {:arrived, _id, _text, _album}
      assert :ok = Fake.release(fake, held)
      assert next_arrival() == {held.id, "later", nil}
      assert_raise ArgumentError, ~r/released already/, fn -> Fake.release(fake, held) end

      deleted = Fake.deliver(fake, "@ana", "gone", hold: true)
      assert {:ok, 1} = Telixir.delete_messages(fake.client, "@ana", [deleted.id])
      assert_raise ArgumentError, ~r/isn't held/, fn -> Fake.release(fake, deleted) end
      assert :ok = Fake.release(fake, [])

      other = Fake.start()
      foreign = Fake.deliver(other, "@ana", "hi", hold: true)
      assert_raise ArgumentError, ~r/another fake/, fn -> Fake.release(fake, foreign) end

      assert_raise ArgumentError, ~r/hold must be true or false/, fn ->
        Fake.deliver(fake, "@ana", "x", hold: 1)
      end
    end
  end

  test "without holds, ids follow the account's updates; an album the bot sends has its own id",
       %{fake: fake} do
    first = Fake.deliver(fake, "@ana", "one")
    assert {:ok, _edited} = Fake.edit(fake, first, "two")
    # The edit took an update of its own.
    assert Fake.deliver(fake, "@ana", "three").id == first.id + 2

    [held, _second] = hold_album(fake)
    photo = {:binary, "jpeg", "room.jpg"}
    assert {:ok, [sent, _second]} = Telixir.send_album(fake.client, "@ana", [photo, photo])
    assert sent.album_id != held.album_id
  end

  test "the race of an album's caption, every time: the order decides what the bot says" do
    fake = Fake.start(handlers: [HastyBot])

    [with_text, plain] = hold_album(fake)
    Fake.release(fake, plain)
    Fake.assert_sent(fake, "@ana", "Rejected")
    Fake.release(fake, with_text)
    Fake.assert_sent(fake, "@ana", "Saved: 3 rooms")

    [first, _held] = hold_album(fake)
    Fake.release(fake, first)
    Fake.assert_sent(fake, "@ana", "Saved: 3 rooms")
    assert :ok = Fake.refute_sent(fake, "@ana", "Rejected")
  end

  defp hold_album(fake),
    do: Fake.deliver_album(fake, "@ana", [:photo, :photo], caption: "3 rooms", hold: true)

  defp next_arrival do
    assert_receive {:arrived, id, text, album_id}
    {id, text, album_id}
  end
end
