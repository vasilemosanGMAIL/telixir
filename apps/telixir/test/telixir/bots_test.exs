defmodule Telixir.BotsTest do
  # Buttons, button presses and commands, for a bot logged in on FakeTelegram over TCP.
  use ExUnit.Case, async: true

  doctest Telixir.Callback
  doctest Telixir.Client.Keyboard
  doctest Telixir.Contact
  doctest Telixir.Location

  # A made-up token, in @BotFather's shape.
  alias Telixir.Client.Updates
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @token "123456:AAE-fake_bot_token"
  @bot 123_456
  @ana 7

  defmodule Presses do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_callback(%Telixir.Callback{} = callback, test) do
      send(test, {:callback, callback})
      :ok
    end
  end

  describe "buttons on sent messages" do
    test "inline rows go out as replyInlineMarkup, and the sent message shows them" do
      %{client: client, fake: fake} = setup_bot()

      rows = [
        [
          Telixir.Button.callback("House", "type:house"),
          Telixir.Button.callback("Flat", "type:flat")
        ],
        [Telixir.Button.url("Site", "https://example.com"), Telixir.Button.copy("Code", "X1")]
      ]

      assert {:ok, %Telixir.Message{buttons: [[house, flat], [site, code]]}} =
               Telixir.send_message(client, "@ana", "Which type?", buttons: rows)

      assert %Telixir.Button{text: "House", type: :callback, data: "type:house", row: 0} = house
      assert %Telixir.Button{column: 1, data: "type:flat"} = flat
      assert %Telixir.Button{type: :url, url: "https://example.com", row: 1} = site
      assert %Telixir.Button{type: :copy, value: "X1"} = code

      assert [%{reply_markup: %{_: :replyInlineMarkup, rows: [first, _second]}}] =
               FakeTelegram.sent(fake)

      assert %{_: :keyboardInlineButtonRow, buttons: [%{_: :keyboardInlineButton} | _rest]} =
               first
    end

    test "a reply keyboard with its options; :remove; :force_reply" do
      %{client: client, fake: fake} = setup_bot()

      buttons = [
        [Telixir.Button.text("Rent"), Telixir.Button.text("Buy")],
        [Telixir.Button.request_phone("Phone"), Telixir.Button.request_location("Where")]
      ]

      assert {:ok, %Telixir.Message{buttons: [[rent, _buy], [phone, where]]}} =
               Telixir.send_message(client, "@ana", "Looking to?",
                 buttons: buttons,
                 keyboard: [one_time: true, placeholder: "Pick one"]
               )

      assert %Telixir.Button{type: :text, inline?: false} = rent
      assert {phone.type, where.type} == {:request_phone, :request_location}

      assert {:ok, _hidden} = Telixir.send_message(client, "@ana", "Thanks", buttons: :remove)

      assert {:ok, _reply} =
               Telixir.send_message(client, "@ana", "Your budget?",
                 buttons: :force_reply,
                 keyboard: [placeholder: "EUR"]
               )

      sent = FakeTelegram.sent(fake)
      assert [keyboard, hide, force] = Enum.map(sent, & &1.reply_markup)

      assert %{_: :replyKeyboardMarkup, resize: true, single_use: true} = keyboard
      assert %{placeholder: "Pick one", persistent: false, selective: false} = keyboard
      assert hide == %{_: :replyKeyboardHide, selective: false}

      assert force == %{
               _: :replyKeyboardForceReply,
               single_use: false,
               selective: false,
               placeholder: "EUR"
             }
    end

    test "bad buttons raise before anything is sent" do
      %{client: client, fake: fake} = setup_bot()
      inline = Telixir.Button.callback("Yes", "y")
      reply = Telixir.Button.text("No")

      for {opts, message} <- [
            {[buttons: [[inline, reply]]], "can't be mixed"},
            {[buttons: [inline]], "rows"},
            {[buttons: :nope], "invalid :buttons"},
            {[buttons: [[inline]], keyboard: [one_time: true]], "not inline ones"},
            {[keyboard: [resize: false]], ":keyboard needs"},
            {[buttons: [[reply]], keyboard: [one_time: :yes]], "invalid :one_time"},
            {[buttons: [[reply]], keyboard: [placeholder: 1]], "invalid :placeholder"},
            {[buttons: [[%Telixir.Button{text: "Pay", type: :buy, row: 0, column: 0}]]],
             ":buy button can't be sent"},
            {[buttons: [[%{reply | type: :request_poll}]]], ":request_poll button"}
          ] do
        assert_raise ArgumentError, ~r/#{message}/, fn ->
          Telixir.send_message(client, "@ana", "Hi", opts)
        end
      end

      assert_raise ArgumentError, ~r/1 to 64 bytes, got 65/, fn ->
        Telixir.Button.callback("Long", String.duplicate("x", 65))
      end

      assert_raise ArgumentError, ~r/callback data is a string, got: 42/, fn ->
        Telixir.Button.callback("Number", 42)
      end

      assert_raise ArgumentError, ~r/album can't have :buttons/, fn ->
        Telixir.send_album(client, "@ana", ["a.jpg", "b.jpg"], buttons: [[inline]])
      end

      assert FakeTelegram.sent(fake) == []
    end

    test "edit_message changes the buttons, with or without the text" do
      %{client: client, fake: fake} = setup_bot()
      {:ok, sent} = Telixir.send_message(client, "@ana", "Which type?", buttons: [[yes()]])

      assert {:ok, %Telixir.Message{text: "Type: house", buttons: []}} =
               Telixir.edit_message(sent, "Type: house", buttons: [])

      assert {:ok, %Telixir.Message{buttons: [[%Telixir.Button{text: "Undo"}]]}} =
               Telixir.edit_message(sent, nil,
                 buttons: [[Telixir.Button.callback("Undo", "undo")]]
               )

      assert [with_text, buttons_only] = edits(fake)
      assert %{message: "Type: house", reply_markup: %{rows: []}} = with_text
      assert buttons_only.message == nil

      assert_raise ArgumentError, ~r/give a text, :buttons or both/, fn ->
        Telixir.edit_message(sent, nil)
      end

      for keyboard <- [[[Telixir.Button.text("Flat")]], :remove, :force_reply] do
        assert_raise ArgumentError, ~r/inline buttons only/, fn ->
          Telixir.edit_message(sent, "Type?", buttons: keyboard)
        end
      end
    end
  end

  describe "button presses" do
    test "reach handle_callback in the chat's lane; answered and edited from the callback" do
      %{client: client, fake: fake} = setup_bot()
      start_supervised!({Presses, client: client, arg: self()})

      press(fake, 99, 12, "type:house")
      assert_receive {:callback, %Telixir.Callback{} = callback}, 2_000

      assert %{id: 99, chat_id: @ana, message_id: 12, sender_id: @ana, data: "type:house"} =
               callback

      assert %{sender: %Telixir.User{first_name: "Ana"}, chat_instance: 5, game: nil} = callback
      refute inspect(callback) =~ "raw"

      assert :ok = Telixir.answer(callback)
      assert :ok = Telixir.answer!(callback, "Saved", alert: true, cache_time: 5, url: "t.me/x")

      assert [plain, full] = FakeTelegram.actions(fake, :"messages.setBotCallbackAnswer")
      assert %{query_id: 99, alert: false, cache_time: 0} = plain
      assert plain.message == nil
      assert %{message: "Saved", alert: true, cache_time: 5, url: "t.me/x"} = full

      assert {:ok, %Telixir.Message{id: 12, chat_id: @ana, text: "Type: house"}} =
               Telixir.edit_message(callback, "Type: house")

      assert {:ok, %Telixir.Message{chat_id: @ana}} =
               Telixir.send_message(client, callback, "Noted")

      assert Updates.await_synced({:bots_test, :not_started}) == :not_running

      assert_raise ArgumentError, ~r/invalid :alert/, fn ->
        Telixir.answer(callback, "x", alert: 1)
      end
    end

    test "callback_message/2 fetches the pressed message; reply/3 sends to its chat" do
      stored =
        Defaults.object(:message,
          id: 12,
          out: true,
          peer_id: %{_: :peerUser, user_id: @ana},
          message: "Which type?"
        )

      %{client: client, fake: fake} = setup_bot(stored_messages: %{12 => stored})
      start_supervised!({Presses, client: client, arg: self()})

      press(fake, 101, 12, "type:flat")
      press(fake, 102, 13, "gone")
      assert_receive {:callback, %Telixir.Callback{message_id: 12} = callback}, 2_000
      assert_receive {:callback, %Telixir.Callback{message_id: 13} = gone}, 2_000

      assert {:ok, %Telixir.Message{id: 12, text: "Which type?"}} =
               Telixir.callback_message(callback)

      assert %Telixir.Message{id: 12} = Telixir.callback_message!(callback, timeout: 5_000)

      assert {:error, %Telixir.Error{type: :message_not_found}} = Telixir.callback_message(gone)
      assert_raise Telixir.Error, fn -> Telixir.callback_message!(gone) end

      assert {:ok, %Telixir.Message{chat_id: @ana, text: "Flat it is"} = sent} =
               Telixir.reply(callback, "Flat it is")

      assert sent.reply_to_id == nil
      assert %Telixir.Message{text: "Noted"} = Telixir.reply!(callback, "Noted")
    end

    test "Telegram's errors come back from answer/3" do
      %{fake: fake, client: client} = setup_bot()
      start_supervised!({Presses, client: client, arg: self()})

      expired = {400, "QUERY_ID_INVALID"}
      :ok = FakeTelegram.fail(fake.state, :"messages.setBotCallbackAnswer", [expired, expired])

      press(fake, 100, 12, "late")
      assert_receive {:callback, callback}, 2_000

      assert {:error, %Telixir.Error{type: :query_id_invalid}} =
               Telixir.answer(callback, "Too late")

      assert_raise Telixir.Error, fn -> Telixir.answer!(callback) end
    end
  end

  defp yes, do: Telixir.Button.callback("Yes", "y")

  defp press(fake, query_id, msg_id, data) do
    update = %{
      _: :updateBotCallbackQuery,
      query_id: query_id,
      user_id: @ana,
      peer: %{_: :peerUser, user_id: @ana},
      msg_id: msg_id,
      chat_instance: 5,
      data: data
    }

    FakeTelegram.push_updates(fake, %{
      _: :updates,
      updates: [update],
      users: [FakeTelegram.directory_user(@ana, username: "ana", first_name: "Ana")],
      chats: [],
      date: 0,
      seq: 0
    })
  end

  defp edits(fake) do
    for {:"messages.editMessage", request} <- FakeTelegram.requests(fake), do: request
  end

  defp setup_bot(fake_opts \\ []) do
    fake =
      FakeTelegram.start(
        [
          bot_tokens: %{@token => %{id: @bot, username: "listings_bot"}},
          directory: [FakeTelegram.directory_user(@ana, username: "ana", first_name: "Ana")]
        ] ++ fake_opts
      )

    name = {:bots_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    {:ok, %Telixir.User{bot?: true}} = Telixir.login(name, bot_token: @token)
    :ok = await_sync(name)
    %{client: name, fake: fake}
  end

  # The engine drops pushed updates until it has fetched where it starts (updates.getState).
  defp await_sync(name), do: :ok = Updates.await_synced(name)
end
