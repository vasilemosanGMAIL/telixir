defmodule Telixir.Test.CaseTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    reset: "/cancel",
    pace: 50,
    timeout: 2_000

  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup
  alias Telixir.Test.Suite
  alias Telixir.Test.Transcript

  test "a flow: command, buttons, replies skipped and matched", %{chat: chat} do
    assert %Telixir.Message{text: "/create"} = send!(chat, "/create")

    reply = assert_reply(chat, ~r/Choose the type/)
    assert Telixir.Button.labels(reply.buttons) == ["House", "Apartment"]
    assert %Telixir.CallbackAnswer{} = click!(reply, "House")
    assert %Telixir.CallbackAnswer{} = assert_answer(chat, ~r//)

    assert %Telixir.Message{text: "Fill in the form and send it"} =
             assert_reply(chat, "Fill in the form", skip: 1)

    send!(chat, Telixir.Text.bold("hello"))
    assert_reply(chat, &(&1.text == "Echo: hello"))
    send!(chat, "silent")
    assert :ok = refute_reply(chat, timeout: 200)
  end

  test "a sequence, with others between, and no rejection", %{chat: chat} do
    fake = Suite.get(:agent)
    say = fn texts -> for text <- texts, do: FakeTelegram.incoming(fake, 7, text) end

    say.(["Received", "tip", "Confirmed", "Viewing on Monday"])

    assert [%Telixir.Message{text: "Received"}, %Telixir.Message{text: "Confirmed"}] =
             assert_replies(chat, ["Received", ~r/Confirmed/], refute: ~r/Rejected/)

    assert [%Telixir.Message{text: "Viewing on Monday"}] =
             refute_reply(chat, ~r/Rejected/, timeout: 300)

    assert transcript(chat) =~
             ~s(← "Received"\n  ← "tip"\n  ← "Confirmed"\n  ← "Viewing on Monday")

    say.(["Received", "Rejected: no photo"])

    refuted =
      assert_raise ExUnit.AssertionError, fn ->
        assert_replies(chat, ["Received", "Confirmed"], refute: ~r/Rejected/)
      end

    assert refuted.message =~ ~s(expected no reply matching ~r/Rejected/, got: "Rejected: no)

    say.(["tip", "Rejected again"])

    late =
      assert_raise ExUnit.AssertionError, fn ->
        refute_reply(chat, ~r/Rejected/, timeout: 60_000)
      end

    assert late.message =~ ~s(← "tip"\n  ← "Rejected again")

    assert_raise ExUnit.AssertionError, ~r/no reply matching "Confirmed" within 100 ms/, fn ->
      assert_replies(chat, ["Confirmed"], timeout: 100)
    end
  end

  test "photos and files, one or several", %{chat: chat} do
    photo = {:binary, :crypto.strong_rand_bytes(2_000), "room.jpg"}
    file = {:binary, "a,b\n", "data.csv"}

    assert [%Telixir.Message{media: %Telixir.Photo{}}] =
             send_photos!(chat, [photo], caption: "Living room")

    assert_reply(chat, "Got 1 file")
    assert [_one, _two] = send_photos!(chat, [photo, photo])
    assert_reply(chat, "Got 2 files")

    assert [%Telixir.Message{media: %Telixir.Document{file_name: "data.csv"}}] =
             send_files!(chat, [file])

    assert_reply(chat, "Got 1 file")
    assert [_one, _two] = send_files!(chat, [file, file])
    assert_reply(chat, "Got 2 files")
  end

  test "edits", %{chat: chat} do
    fake = Suite.get(:agent)
    id = FakeTelegram.incoming(fake, 7, "Draft")
    assert_reply(chat, "Draft")
    FakeTelegram.incoming(fake, 7, "Final", edit: id)
    assert %Telixir.Message{id: ^id, text: "Final"} = assert_edit(chat, ~r/Final/, message: id)
  end

  test "a failure shows the conversation", %{chat: chat} do
    send!(chat, "/create")
    reply = assert_reply(chat, ~r/Choose/)

    error0 =
      assert_raise ExUnit.AssertionError, fn ->
        assert_reply(chat, ~r/Something else/, timeout: 300)
      end

    assert error0.message =~ "no reply matching ~r/Something else/ within 300 ms"
    assert error0.message =~ "Conversation with @listings_bot, oldest first:"
    assert error0.message =~ "→ /create"

    assert error0.message =~
             ~s(← "Choose the type of property" [buttons: House | Apartment])

    error1 = assert_raise ExUnit.AssertionError, fn -> click!(reply, "Land") end
    assert error1.message =~ ~s(pressing "Land" failed: no button "Land")

    send!(chat, "ping")
    error2 = assert_raise ExUnit.AssertionError, fn -> assert_reply(chat, "pong") end
    assert error2.message =~ ~s(expected a reply matching "pong", got: "Echo: ping")

    send!(chat, "again")
    error3 = assert_raise ExUnit.AssertionError, fn -> refute_reply(chat, timeout: 1_000) end
    assert error3.message =~ ~s(expected no reply, got: "Echo: again")

    error4 = assert_raise ExUnit.AssertionError, fn -> assert_edit(chat, "x", timeout: 100) end
    assert error4.message =~ ~s(no edit matching "x" within 100 ms)
    assert transcript(chat) =~ ~s(→ (pressed "Land"\))
  end

  test "a closed chat and an edit that doesn't match fail with the conversation", %{chat: chat} do
    fake = Suite.get(:agent)
    id = FakeTelegram.incoming(fake, 7, "Draft")
    assert_reply(chat, "Draft")
    FakeTelegram.incoming(fake, 7, "Other", edit: id)
    error = assert_raise ExUnit.AssertionError, fn -> assert_edit(chat, "Final") end
    assert error.message =~ ~s(expected an edit matching "Final", got: "Other")

    :ok = Telixir.Conversation.close(chat.conversation)

    for {check, text} <- [
          {fn -> assert_reply(chat, "x") end, "waiting for a reply failed"},
          {fn -> refute_reply(chat, timeout: 100) end, "waiting failed"},
          {fn -> refute_reply(chat, "x", timeout: 100) end, "waiting for a reply failed"},
          {fn -> assert_replies(chat, ["x"]) end, "waiting for a reply failed"},
          {fn -> assert_edit(chat, "x") end, "waiting for an edit failed"},
          {fn -> send!(chat, "x") end, "sending a message failed"},
          {fn -> send_photos!(chat, [{:binary, "p", "p.jpg"}]) end, "sending photos failed"}
        ] do
      assert_raise ExUnit.AssertionError, ~r/#{text}/, check
    end
  end

  test "chats named by id or user, labelled in the transcript", %{
    telixir_client: client,
    chat: chat
  } do
    {:ok, me} = Telixir.me(client)

    for peer <- [42, me] do
      {:ok, other} = Chat.open(client, peer)
      assert Chat.transcript(other) == "Conversation with chat 42, oldest first:\n  (nothing yet)"
      :ok = Chat.close(other)
    end

    send!(chat, "/create")
    reply = assert_reply(chat, ~r/Choose/)
    Process.put(Chat, chat)
    click!(reply, {0, 1})
    assert_reply(chat, "Template for commercial")
    assert_reply(chat, "Fill in the form")
    assert transcript(chat) =~ "(pressed \"button at row 0, column 1\")"
  end

  test "async tests are refused" do
    code =
      quote do
        defmodule Telixir.Test.CaseTest.Async do
          use Telixir.Test.Case, chat: "@listings_bot", async: true
        end
      end

    assert_raise ArgumentError, ~r/async must be false/, fn -> Code.eval_quoted(code) end
  end

  test "sends are paced", %{chat: chat} do
    start = System.monotonic_time(:millisecond)
    send!(chat, "one")
    send!(chat, "two")
    assert System.monotonic_time(:millisecond) - start >= 50
    assert_reply(chat, "Echo: one")
    assert_reply(chat, "Echo: two")
  end

  test "describing messages for the transcript" do
    long = String.duplicate("x", 400)

    message = %Telixir.Message{
      id: 1,
      chat_id: 7,
      text: long,
      media: %Telixir.Document{id: 1, file_name: "a.pdf"}
    }

    assert Transcript.describe(message) =~ ~r/x…" \[file a\.pdf\]$/

    assert Transcript.describe(%{message | text: nil, media: %{_: :messageMediaGeo}}) ==
             ~s("" [messageMediaGeo])

    assert Transcript.describe(%{message | text: "x", media: %Telixir.Photo{id: 1}}) ==
             ~s("x" [photo])

    assert Transcript.describe(%{message | text: "x", media: %Telixir.Document{id: 1}}) ==
             ~s("x" [file])
  end

  test "control characters are escaped: one event per line, valid in a JUnit XML report" do
    button = %Telixir.Button{text: "Red\e[31m", type: :callback, row: 0, column: 0}

    message = %Telixir.Message{
      id: 1,
      chat_id: 7,
      text: "a\u0001b\nc",
      media: %Telixir.Document{id: 1, file_name: "x\ty.pdf"},
      buttons: [[button]]
    }

    events = [
      {:sent, "Address: Main St 1\r\nRooms: 4"},
      {:pressed, "Ho\u0001use"},
      {:received, message},
      {:received, %{message | text: "ok\n", media: nil, buttons: []}}
    ]

    assert Transcript.format("@bot", events) == """
           Conversation with @bot, oldest first:
             → Address: Main St 1\\r\\nRooms: 4
             → (pressed "Ho\\x01use")
             ← "a\\x01b\\nc" [file x\\ty.pdf] [buttons: Red\\e[31m]
             ← "ok\\n"\
           """

    long = String.duplicate("y", 400)
    assert Transcript.format("@bot", [{:sent, long}]) =~ ~r/→ y{300}…$/
  end

  test "with cleanup: what the test sent and read is deleted after it", %{
    chat: chat,
    telixir_client: client
  } do
    fake = Suite.get(:agent)
    # The case's own chat (no cleanup) makes way for one with cleanup.
    :ok = Chat.close(chat)
    deleted = FakeTelegram.deleted(fake)
    before = length(deleted)

    # on_exit callbacks run newest first: this one checks after the chat's cleanup.
    on_exit(fn ->
      now = FakeTelegram.deleted(fake)
      assert [%{_: :"messages.deleteMessages", revoke: true, id: ids}] = Enum.drop(now, before)

      # The reset command, its answer, the send and the reply.
      assert length(ids) == 4
    end)

    opts = [chat: "@listings_bot", reset: "/cancel", pace: 50, cleanup: true]
    %{chat: clean} = Setup.open_chat(%{telixir_client: client}, opts)
    send!(clean, "/create")
    assert_reply(clean, ~r/Choose the type/)
  end

  test "a cleanup that fails is logged, not raised", %{chat: chat} do
    fake = Suite.get(:agent)
    send!(chat, "ping")
    assert_reply(chat, "Echo: ping")

    :ok =
      FakeTelegram.fail(fake.state, :"messages.deleteMessages", [
        {403, "MESSAGE_DELETE_FORBIDDEN"}
      ])

    log = ExUnit.CaptureLog.capture_log(fn -> assert Cleanup.run(chat) == :ok end)
    assert log =~ "Telixir.Test: couldn't delete the test's messages: MESSAGE_DELETE_FORBIDDEN"
    refute log =~ "ping"
  end

  test "a press outside a Telixir.Test test raises plainly", %{chat: chat} do
    send!(chat, "/create")
    reply = assert_reply(chat, ~r/Choose/)
    Process.delete(Chat)
    assert %Telixir.CallbackAnswer{} = click!(reply, {0, 1})
    assert_reply(chat, "Template for commercial")
    assert_reply(chat, "Fill in the form")

    assert_raise ExUnit.AssertionError, ~r/can.t be pressed/, fn ->
      click!(reply, %Telixir.Button{text: "Gone", type: :game, row: 9, column: 9})
    end
  end
end
