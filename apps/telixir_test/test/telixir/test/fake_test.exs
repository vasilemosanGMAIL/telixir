defmodule Telixir.Test.FakeTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Upload
  alias Telixir.Test.Fake
  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects
  alias Telixir.TL.Check

  doctest Telixir.Test.Fake.Media

  # A bot as an app would write it: commands, buttons, presses, edits.
  defmodule ListingsBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, _state) do
      case Telixir.Message.command(message) do
        {"offer", query} -> offer(message, query)
        {"bye", _args} -> Telixir.delete_message(message)
        {"me", _args} -> me(message)
        _other -> Telixir.reply(message, "Try /offer")
      end
    end

    @impl Telixir.Handler
    def handle_callback(%Telixir.Callback{data: "type:" <> type} = callback, _state) do
      :ok = Telixir.answer(callback, "Saved")
      {:ok, _edited} = Telixir.edit_message(callback, "Type: #{type}", buttons: [])
    end

    def handle_callback(%Telixir.Callback{} = callback, _state), do: Telixir.answer(callback)

    defp offer(message, query) do
      rows = [
        [
          Telixir.Button.callback("House", "type:house"),
          Telixir.Button.callback("Flat", "type:flat")
        ],
        [
          Telixir.Button.callback("Later", "later"),
          Telixir.Button.url("Site", "https://example.com")
        ]
      ]

      Telixir.typing(message.client, message, fn -> :ok end)
      Telixir.reply(message, "3 homes for #{query}", buttons: rows)
    end

    defp me(message) do
      {:ok, me} = Telixir.me(message.client)
      Telixir.send_message(message.client, message, "I am @#{me.username}")
    end
  end

  # A bot that crashes on "/boom", and answers presses without editing.
  defmodule FragileBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: "/boom"}, _state), do: raise("the oven is on fire")

    def handle_message(%Telixir.Message{text: "/two"} = message, _state) do
      {:ok, _first} = Telixir.reply(message, "first")
      Telixir.reply(message, "second", buttons: [[Telixir.Button.callback("Ok", "ok")]])
    end

    def handle_message(%Telixir.Message{text: "/late"} = message, _state),
      do: Telixir.reply(message, "Wait", buttons: [[Telixir.Button.callback("Late", "late")]])

    def handle_message(%Telixir.Message{} = message, _state), do: Telixir.reply(message, "fine")

    @impl Telixir.Handler
    def handle_callback(%Telixir.Callback{data: "late"} = callback, _state) do
      Process.sleep(50)
      Telixir.answer(callback, "Late")
    end

    def handle_callback(%Telixir.Callback{} = callback, _state),
      do: Telixir.answer(callback, "Noted")
  end

  # A bot that takes what users share, and sends media, keyboards and pins.
  defmodule AgentBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{media: %Telixir.Contact{} = contact} = message, _state),
      do: Telixir.reply(message, "Thanks, #{contact.first_name}")

    def handle_message(%Telixir.Message{media: %Telixir.Location{} = location} = message, _state),
      do: Telixir.reply(message, "Near #{location.latitude}, #{location.longitude}")

    def handle_message(%Telixir.Message{media: %Telixir.Photo{}} = message, _state),
      do: Telixir.reply(message, "Nice photo: #{message.text}")

    def handle_message(
          %Telixir.Message{media: %Telixir.Document{file_name: name}} = message,
          _state
        ),
        do: Telixir.reply(message, "Got #{name}")

    def handle_message(%Telixir.Message{text: "/share"} = message, _state) do
      rows = [
        [Telixir.Button.request_phone("Share my number")],
        [Telixir.Button.request_location("Where I am"), Telixir.Button.text("Skip")]
      ]

      Telixir.reply(message, "Share?", buttons: rows, keyboard: [one_time: true])
    end

    def handle_message(%Telixir.Message{text: "/photo"} = message, _state),
      do:
        Telixir.send_photo(message.client, message, {:binary, "jpeg", "house.jpg"},
          caption: "House"
        )

    def handle_message(%Telixir.Message{text: "/album"} = message, _state) do
      files = [{:binary, "a", "a.jpg"}, {:binary, "b", "b.jpg"}]
      Telixir.send_album(message.client, message, files, caption: "Two rooms")
    end

    def handle_message(%Telixir.Message{text: "/pin"} = message, _state),
      do: Telixir.pin_message(message)

    def handle_message(%Telixir.Message{} = message, _state),
      do: Telixir.reply(message, "You said: #{message.text}")
  end

  test "a conversation with a bot: commands, buttons, presses and edits" do
    fake = Fake.start(handlers: [ListingsBot])

    request = Fake.deliver(fake, "@ana", "/offer 3 rooms")
    assert %Telixir.Message{text: "/offer 3 rooms", outgoing?: false} = request
    assert %Telixir.User{username: "ana", first_name: "Ana", id: ana_id} = request.sender

    offer = Fake.assert_sent(fake, "@ana", ~r/3 homes for 3 rooms/)
    assert %Telixir.Message{reply_to_id: reply_to, chat_id: ^ana_id, outgoing?: true} = offer
    assert reply_to == request.id

    assert [["House", "Flat"], ["Later", "Site"]] =
             Enum.map(offer.buttons, &Enum.map(&1, fn b -> b.text end))

    assert %Telixir.CallbackAnswer{text: "Saved"} = Fake.click(fake, offer, "House")
    assert %{text: "Saved", alert?: false} = Fake.assert_answered(fake, "Saved")

    edited = Fake.assert_edited(fake, "@ana", "Type: house")
    assert %Telixir.Message{id: id, buttons: []} = edited
    assert id == offer.id

    assert %Telixir.CallbackAnswer{} = Fake.click(fake, offer, {1, 0})
    assert %{text: nil} = Fake.assert_answered(fake, nil)

    assert [%Telixir.Message{text: "3 homes for 3 rooms"}] = Fake.sent(fake, to: "@ana")
    assert [_edit] = Fake.edits(fake)
    assert length(Fake.answers(fake)) == 2
  end

  test "updates come on the main session, not on the one that last sent a file part" do
    fake = Fake.start(handlers: [ListingsBot])

    # The parts go on the client's media session, which opened with invokeWithoutUpdates:
    # Telegram pushes nothing there, even when it spoke last.
    file = {:binary, :crypto.strong_rand_bytes(1_000), "plan.pdf"}
    assert {:ok, %{size: 1_000}} = Upload.upload(fake.client, file, [])

    Fake.deliver(fake, "@ana", "/offer Utrecht")
    Fake.assert_sent(fake, "@ana", "3 homes for Utrecht")
  end

  test "a string matches the text it's part of, and \"\" a message without text" do
    fake = Fake.start(handlers: [{ListingsBot, arg: nil}])
    Fake.deliver(fake, "@ana", "/offer Utrecht")
    assert %Telixir.Message{text: "3 homes for Utrecht"} = Fake.assert_sent(fake, "@ana", "homes")

    Fake.deliver(fake, "@ana", "/offer Delft")

    assert_raise ExUnit.AssertionError, ~r/matching "", got/, fn ->
      Fake.assert_sent(fake, "@ana", "", timeout: 50)
    end
  end

  test "each assertion takes its own message, and failures say what was sent" do
    fake = Fake.start(handlers: [{ListingsBot, arg: nil}])

    Fake.deliver(fake, "@ana", "hello")
    Fake.deliver(fake, "@ana", "hi again")
    Fake.assert_sent(fake, "@ana", "Try /offer")
    Fake.assert_sent(fake, "@ana", &(&1.text == "Try /offer"))

    missing =
      assert_raise ExUnit.AssertionError, fn ->
        Fake.assert_sent(fake, "@ana", "Try /offer", timeout: 50)
      end

    assert missing.message =~
             ~s(expected a message sent to "@ana" matching "Try /offer", got nothing)

    Fake.deliver(fake, "@bob", "hey")
    Fake.assert_sent(fake, "@bob", ~r/offer/)
    assert :ok = Fake.refute_sent(fake, "@ana", timeout: 50)

    Fake.deliver(fake, "@ana", "more")

    unexpected =
      assert_raise ExUnit.AssertionError, fn -> Fake.refute_sent(fake, "@ana", timeout: 200) end

    assert unexpected.message =~ ~s(got ["Try /offer"])

    unedited =
      assert_raise ExUnit.AssertionError, fn ->
        Fake.assert_edited(fake, "@ana", ~r/Type/, timeout: 50)
      end

    assert unedited.message =~ "edited in the chat with"

    unanswered =
      assert_raise ExUnit.AssertionError, fn -> Fake.assert_answered(fake, "x", timeout: 50) end

    assert unanswered.message =~ ~s(expected an answer "x", got [])
  end

  test "the account, deletions, users, replies, and what isn't faked" do
    fake = Fake.start(handlers: [ListingsBot], me: [username: "homes_bot", first_name: "Homes"])

    assert %Telixir.User{username: "homes_bot", bot?: true, id: 100} = Fake.me(fake)
    assert {:ok, %Telixir.User{username: "homes_bot"}} = Telixir.me(fake.client)

    Fake.deliver(fake, "@ana", "/me")
    Fake.assert_sent(fake, "@ana", "I am @homes_bot")

    bye = Fake.deliver(fake, "@ana", "/bye", reply_to: 1)
    assert bye.reply_to_id == 1
    assert_eventually(fn -> Fake.deleted(fake) == [bye.id] end)

    ana = Fake.user(fake, "@Ana")
    assert %Telixir.User{username: "ana"} = ana
    assert Fake.user(fake, ana).id == ana.id
    assert Fake.user(fake, ana.id).id == ana.id
    assert %Telixir.Message{sender_id: id} = Fake.deliver(fake, ana, "/me", reply_to: bye)
    assert id == ana.id

    assert_raise ArgumentError, ~r/knows no user 5/, fn -> Fake.deliver(fake, 5, "hi") end

    assert {:error, %Telixir.Error{message: "METHOD_NOT_FAKED"}} =
             Telixir.invoke(fake.client, %{_: :"messages.getDialogFilters"})

    assert {:error, %Telixir.Error{message: "USERNAME_NOT_OCCUPIED"}} =
             Telixir.send_message(fake.client, "@nobody_here", "hi")

    assert {:ok, %Telixir.Message{chat_id: 100}} = Telixir.send_message(fake.client, "me", "note")
    assert :ok = Telixir.mark_read(fake.client, ana)
  end

  test "clicks need a callback button that's there" do
    fake = Fake.start(handlers: [ListingsBot])
    Fake.deliver(fake, "@ana", "/offer flats")
    offer = Fake.assert_sent(fake, "@ana", ~r/3 homes/)

    assert_raise ArgumentError, ~r/"Site" is a url button/, fn ->
      Fake.click(fake, offer, "Site")
    end

    assert_raise ArgumentError, ~r/no button "Nope".*"House"/, fn ->
      Fake.click(fake, offer, "Nope")
    end

    assert {:error, %Telixir.Error{message: "MESSAGE_ID_INVALID"}} =
             Telixir.edit_message(%{offer | id: 999}, "gone")
  end

  test "a user account, its name and client options" do
    fake =
      Fake.start(
        name: :fake_user_account,
        users: ["@ana"],
        me: [bot?: false, username: "agent", first_name: "Agent"],
        client: [flood_sleep_threshold: 5]
      )

    assert fake.client == :fake_user_account
    assert %Telixir.User{bot?: false, username: "agent"} = Fake.me(fake)
    assert {:ok, _message} = Telixir.send_message(:fake_user_account, "@ana", "Viewing at 15:00?")
    assert [%Telixir.Message{text: "Viewing at 15:00?"}] = Fake.sent(fake)
  end

  test "groups: users post in them, and the bot answers there" do
    fake = Fake.start(handlers: [AgentBot])
    group = Fake.group(fake, "Listings Amsterdam")
    assert %Telixir.Chat{type: :group, title: "Listings Amsterdam", id: group_id} = group
    assert group_id < 0
    assert Fake.group(fake, "listings amsterdam").id == group_id

    posted = Fake.deliver(fake, "@ana", "hello", chat: group)

    assert %Telixir.Message{chat_id: ^group_id, chat: %Telixir.Chat{title: "Listings Amsterdam"}} =
             posted

    assert %Telixir.User{username: "ana"} = posted.sender

    reply = Fake.assert_sent(fake, group, "You said: hello")
    assert reply.chat_id == group_id
    assert reply.reply_to_id == posted.id
    :ok = Fake.refute_sent(fake, "@ana", timeout: 50)

    Fake.deliver(fake, "@bob", "hi", chat: {:group, "Listings Amsterdam"})
    Fake.assert_sent(fake, {:group, "Listings Amsterdam"}, "You said: hi")

    Fake.deliver(fake, "@ana", "/share", chat: group)
    ask = Fake.assert_sent(fake, group, "Share?")

    assert_raise ArgumentError, ~r/pass :from/, fn -> Fake.click(fake, ask, "Skip") end
    assert %Telixir.Message{chat_id: ^group_id} = Fake.click(fake, ask, "Skip", from: "@bob")
    Fake.assert_sent(fake, group, "You said: Skip")

    assert_raise ArgumentError, ~r/knows no group -9/, fn ->
      Fake.deliver(fake, "@ana", "x", chat: %Telixir.Chat{id: -9, type: :group})
    end
  end

  test "media: what users share, and photos and albums the bot sends" do
    fake = Fake.start(handlers: [AgentBot])

    photo = Fake.deliver(fake, "@ana", :photo, caption: "The garden")
    assert %Telixir.Message{text: "The garden", media: %Telixir.Photo{}} = photo
    Fake.assert_sent(fake, "@ana", "Nice photo: The garden")

    plan = Fake.deliver(fake, "@ana", {:document, "floor-plan.pdf"})

    assert %Telixir.Document{file_name: "floor-plan.pdf", mime_type: "application/pdf"} =
             plan.media

    Fake.assert_sent(fake, "@ana", "Got floor-plan.pdf")

    contact = Fake.deliver(fake, "@ana", {:contact, "+31600000000"})
    assert %Telixir.Contact{phone: "+31600000000", first_name: "Ana"} = contact.media
    assert contact.media.user_id == contact.sender_id
    Fake.assert_sent(fake, "@ana", "Thanks, Ana")

    Fake.deliver(fake, "@ana", {:location, 52.37, 4.89})
    Fake.assert_sent(fake, "@ana", "Near 52.37, 4.89")

    Fake.deliver(fake, "@ana", "/photo")
    assert %Telixir.Message{media: %Telixir.Photo{}} = Fake.assert_sent(fake, "@ana", "House")

    Fake.deliver(fake, "@ana", "/album")
    first = Fake.assert_sent(fake, "@ana", "Two rooms")
    second = Fake.assert_sent(fake, "@ana", "")
    assert first.album_id != nil and first.album_id == second.album_id

    assert_raise ArgumentError, ~r/can't send :video/, fn ->
      Fake.deliver(fake, "@ana", :video)
    end
  end

  test "reply keyboards: a tap sends the label, the user's contact or a location" do
    fake = Fake.start(handlers: [AgentBot])
    ana = Fake.user(fake, "@ana")

    Fake.deliver(fake, ana, "/share")
    ask = Fake.assert_sent(fake, ana, "Share?")
    assert [[%Telixir.Button{type: :request_phone}], [_where, _skip]] = ask.buttons

    shared = Fake.click(fake, ask, "Share my number")

    assert %Telixir.Message{media: %Telixir.Contact{user_id: user_id, phone: "+99966" <> _id}} =
             shared

    assert user_id == ana.id
    Fake.assert_sent(fake, ana, "Thanks, Ana")

    assert %Telixir.Message{media: %Telixir.Contact{phone: "+31611111111"}} =
             Fake.click(fake, ask, "Share my number", phone: "+31611111111")

    Fake.assert_sent(fake, ana, "Thanks, Ana")

    Fake.click(fake, ask, "Where I am")
    Fake.assert_sent(fake, ana, "Near 52.3676, 4.9041")
    Fake.click(fake, ask, {1, 0}, location: {51.92, 4.48})
    Fake.assert_sent(fake, ana, "Near 51.92, 4.48")

    assert %Telixir.Message{text: "Skip", outgoing?: false} = Fake.click(fake, ask, "Skip")
    Fake.assert_sent(fake, ana, "You said: Skip")
  end

  test "Telegram's refusals, fetching and pinning messages, and what isn't faked" do
    fake = Fake.start(handlers: [ListingsBot])
    Fake.deliver(fake, "@ana", "/offer 2 rooms")
    offer = Fake.assert_sent(fake, "@ana", ~r/3 homes/)

    assert {:error, %Telixir.Error{type: :message_not_modified}} =
             Telixir.edit_message(offer, offer.text, buttons: offer.buttons)

    assert {:ok, %Telixir.Message{text: "Gone"}} =
             Telixir.edit_message(offer, "Gone", buttons: [])

    callback = %Telixir.Callback{
      id: 1,
      chat_id: offer.chat_id,
      message_id: offer.id,
      sender_id: offer.chat_id,
      client: fake.client
    }

    assert {:ok, %Telixir.Message{id: id, text: "Gone"}} = Telixir.callback_message(callback)
    assert id == offer.id

    assert {:error, %Telixir.Error{type: :message_not_found}} =
             Telixir.callback_message(%{callback | message_id: 999})

    assert {:error, %Telixir.Error{type: :query_id_invalid}} =
             Telixir.answer(callback, "never pressed")

    assert %Telixir.CallbackAnswer{text: nil} = Fake.click(fake, offer, "Later")
    Fake.assert_answered(fake, nil)
    later = %{callback | id: 2}
    assert {:error, %Telixir.Error{type: :query_id_invalid}} = Telixir.answer(later, "twice")

    assert :ok = Telixir.pin_message(offer)
    assert [%Telixir.Message{id: ^id, pinned?: true}] = Fake.pinned(fake)
    assert :ok = Telixir.unpin_message(offer)
    assert [] = Fake.pinned(fake)

    unknown_photo = %{_: :inputPhoto, id: 42, access_hash: 0, file_reference: ""}

    resend = %{
      _: :"messages.sendMedia",
      peer: %{_: :inputPeerSelf},
      media: %{_: :inputMediaPhoto, id: unknown_photo},
      message: "",
      random_id: 1
    }

    assert {:error, %Telixir.Error{message: "MEDIA_INVALID"}} =
             Telixir.invoke(fake.client, resend)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Telixir.Error{message: "METHOD_NOT_FAKED"}} = Telixir.react(offer, "👍")
      end)

    assert log =~ "Telixir.Test.Fake doesn't fake messages.sendReaction yet"
  end

  test "the fake's objects match the schema, so a new layer fails here first" do
    user = %{id: 7, access_hash: 49, first_name: "Ana", username: "ana", bot?: false}
    bot = Map.merge(user, %{bot?: true, self?: true})
    message = %{id: 3, chat_id: 7, from_id: 7, out?: false, text: "hi", reply_to: 1, media: nil}

    for object <- [
          Objects.config(443),
          Objects.user(user),
          Objects.user(bot),
          Objects.message(message),
          Objects.updates([], [Objects.user(user)]),
          Objects.short_sent(4),
          Objects.state(4, 2),
          Objects.difference_empty(),
          Objects.affected(4, 1),
          resolved(user),
          Objects.chat(%{id: 500, title: "Listings"}),
          Objects.message(%{message | chat_id: -500, media: Objects.photo(5_000, 10)}),
          Objects.message(%{message | media: Objects.document(5_001, 10, "text/plain", [])}),
          Objects.message(%{message | media: Objects.contact("+99966", "Ana", 7)}),
          Objects.message(%{message | media: Objects.location(52.37, 4.89)}),
          Objects.messages([Objects.message_empty(9)], [], []),
          Objects.updates([], [], [Objects.chat(%{id: 500, title: "Listings"})]),
          Objects.channel(%{id: 700, title: "Listings", access_hash: 7_700}),
          Objects.message(%{message | chat_id: Telixir.Peer.id(:channel, 700)})
        ] do
      assert Check.check(Telixir.TL.Api, object) == :ok
      assert %{_: name} = Objects.full(object)
      assert name == object._
    end
  end

  test "the fake's participants match the schema, in every status, in both kinds of group" do
    supergroup = Telixir.Peer.id(:channel, 700)

    records = [
      Members.record(:creator, 7, rights: Telixir.Member.admin_rights(), rank: "Owner"),
      Members.record(:admin, 7, rights: [:ban_users], rank: "Mod"),
      Members.record(:member, 7, []),
      Members.record(:restricted, 7, restrictions: [:send_media], until: 1_800_000_000),
      Members.record(:banned, 7, restrictions: [:view_messages])
    ]

    participants =
      for chat_id <- [supergroup, -500],
          record <- records,
          Channels.chat?(chat_id) or record.status in [:creator, :admin, :member],
          do: Members.participant(chat_id, 9, record)

    for participant <- participants do
      assert Check.check(Telixir.TL.Api, participant) == :ok
      assert %{_: name} = Objects.full(participant)
      assert name == participant._
    end
  end

  defp assert_eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("never happened")
      true -> Process.sleep(10) && assert_eventually(fun, attempts - 1)
    end
  end

  defp resolved(user) do
    tl_user = Objects.user(user)
    Objects.resolved(tl_user)
  end

  test "a handler crash fails the next assertion, with the exception and where it was" do
    fake = Fake.start(handlers: [FragileBot])
    Fake.deliver(fake, "@ana", "/boom")

    error =
      assert_raise ExUnit.AssertionError, fn ->
        ExUnit.CaptureLog.capture_log(fn -> Fake.assert_sent(fake, "@ana", "fine") end)
      end

    assert error.message =~
             "Telixir.Test.FakeTest.FragileBot.handle_message crashed on updateNewMessage"

    assert error.message =~ "** (RuntimeError) the oven is on fire"
    assert error.message =~ "fake_test.exs"

    # Reported once: the chat goes on.
    Fake.deliver(fake, "@ana", "hello")
    Fake.assert_sent(fake, "@ana", "fine")
  end

  test ":skip, answers by user, refute_answered, and nothing left in the test's mailbox" do
    fake = Fake.start(handlers: [FragileBot])
    Fake.deliver(fake, "@ana", "/two")

    assert_raise ExUnit.AssertionError, ~r/within 1, got \["first"/, fn ->
      Fake.assert_sent(fake, "@ana", "nope", skip: 0, timeout: 50)
    end

    second = Fake.assert_sent(fake, "@ana", "second", skip: 1)
    Fake.refute_sent(fake, "@ana")

    assert %Telixir.CallbackAnswer{text: "Noted"} = Fake.click(fake, second, "Ok")
    Fake.refute_answered(fake, from: "@bob")
    assert %{text: "Noted"} = Fake.assert_answered(fake, "Noted", from: "@ana")
    Fake.refute_answered(fake)
    refute_received :telixir_fake_changed
  end

  test "a watcher that dies is dropped, and the fake goes on" do
    fake = Fake.start(handlers: [FragileBot])
    test = self()

    {watcher, ref} =
      spawn_monitor(fn ->
        :ok = Fake.Server.watch(fake.server)
        send(test, :watching)
      end)

    assert_receive :watching
    assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}
    assert_eventually(fn -> :sys.get_state(fake.server).watchers == %{} end)

    Fake.deliver(fake, "@ana", "hello")
    Fake.assert_sent(fake, "@ana", "fine")
  end

  test "refute_answered fails when the bot answered, with the answers" do
    fake = Fake.start(handlers: [FragileBot])
    Fake.deliver(fake, "@ana", "/two")
    second = Fake.assert_sent(fake, "@ana", "second", skip: 1)
    Fake.click(fake, second, "Ok")

    error =
      assert_raise ExUnit.AssertionError, fn -> Fake.refute_answered(fake, timeout: 30) end

    assert error.message == ~s(expected no answer to a button press, got ["Noted"])
  end

  test "crash_event/4 forwards its own client's crashes only" do
    config = %{client: :mine, server: self()}
    other = %{client: :other, handler: FragileBot}
    own = %{client: :mine, handler: FragileBot}

    assert :ok = Fake.Setup.crash_event([:telixir, :handler, :exception], %{}, other, config)
    refute_received {:"$gen_cast", _crash}

    assert :ok = Fake.Setup.crash_event([:telixir, :handler, :exception], %{}, own, config)
    assert_received {:"$gen_cast", {:crashed, ^own}}
  end

  test "a crash outside an update names only the chat" do
    fake = Fake.start()

    crash = %{
      handler: FragileBot,
      callback: :handle_info,
      update: nil,
      chat: 42,
      kind: :error,
      error: RuntimeError,
      message: "no update here",
      stacktrace: []
    }

    :ok = Fake.Server.crashed(fake.server, crash)

    error =
      assert_raise ExUnit.AssertionError, fn -> Fake.refute_sent(fake, "@ana", timeout: 30) end

    assert error.message =~
             "Telixir.Test.FakeTest.FragileBot.handle_info crashed in chat 42: " <>
               "** (RuntimeError) no update here"

    refute error.message =~ " on "
  end

  test "assert_answered waits for an answer that comes late" do
    fake = Fake.start(handlers: [FragileBot])
    Fake.deliver(fake, "@ana", "/late")
    wait = Fake.assert_sent(fake, "@ana", "Wait")

    assert Fake.click(fake, wait, "Late", timeout: 1) == nil
    assert %{text: "Late"} = Fake.assert_answered(fake, "Late")
  end

  test "a packet that doesn't decrypt is ignored, and the fake goes on" do
    fake = Fake.start(handlers: [FragileBot])
    garbage = :crypto.strong_rand_bytes(72)

    assert :ok = GenServer.call(fake.server, {:packet, nil, garbage})
    assert Process.alive?(fake.server)

    Fake.deliver(fake, "@ana", "hello")
    Fake.assert_sent(fake, "@ana", "fine")
  end
end
