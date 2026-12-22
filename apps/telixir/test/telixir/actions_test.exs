defmodule Telixir.ActionsTest do
  # Forwarding, pinning, reactions, reading and chat actions, against FakeTelegram over TCP.
  use ExUnit.Case, async: true

  alias Telixir.Client.Typing
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @bob 8
  @ana_input %{_: :inputPeerUser, user_id: 7, access_hash: 70}
  @bob_input %{_: :inputPeerUser, user_id: 8, access_hash: 80}

  describe "Telixir.forward_messages/4" do
    test "messages of a chat: the copies come back in order, with where they came from" do
      %{client: client, fake: fake} = setup_client()
      [first, second] = Telixir.get_messages!(client, "@ana", [3, 4])

      assert {:ok, [copy_3, copy_4]} = Telixir.forward_messages(client, "@bob", [second, first])

      assert %Telixir.Message{chat_id: @bob, text: "Listing 4", outgoing?: true} = copy_3
      assert %{id: @ana, name: nil, date: %DateTime{}} = copy_3.forwarded_from
      assert copy_4.text == "Listing 3"
      assert copy_4.id == copy_3.id + 1

      assert [request] = FakeTelegram.actions(fake, :"messages.forwardMessages")

      assert %{from_peer: @ana_input, to_peer: @bob_input, id: [4, 3], silent: false} = request
      assert [a, b] = request.random_id
      assert a != b
    end

    test "ids with from:, 100 per request, options; a forward without its author" do
      %{client: client, fake: fake} = setup_client()
      ids = Enum.to_list(1..150)

      assert {:ok, copies} =
               Telixir.forward_messages(client, "me", ids,
                 from: "@ana",
                 silent: true,
                 drop_author: true,
                 drop_captions: true,
                 schedule: ~U[2030-01-01 09:00:00Z]
               )

      assert length(copies) == 150
      assert Enum.map(copies, & &1.text) == Enum.map(ids, &"Listing #{&1}")
      assert Enum.all?(copies, &(&1.chat_id == @me and &1.forwarded_from == nil))

      assert [first, second] = FakeTelegram.actions(fake, :"messages.forwardMessages")
      assert {length(first.id), length(second.id)} == {100, 50}
      assert %{silent: true, drop_author: true, drop_media_captions: true} = first
      assert first.schedule_date == DateTime.to_unix(~U[2030-01-01 09:00:00Z])
      assert %{_: :inputPeerSelf} = first.to_peer
      random_ids = first.random_id ++ second.random_id
      assert length(Enum.uniq(random_ids)) == 150
    end

    test "a retried request keeps its random ids, so it never forwards twice" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 0)
      :ok = FakeTelegram.fail(fake.state, :"messages.forwardMessages", [{500, "INTERNAL"}])

      assert {:ok, [_copy]} = Telixir.forward_messages(client, "@bob", [5], from: "@ana")

      assert [failed, retried] = FakeTelegram.actions(fake, :"messages.forwardMessages")
      assert failed.random_id == retried.random_id
    end

    test "what Telegram skips is nil; to a channel; captions dropped without the author" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok,
              [%Telixir.Message{text: "Listing 5"}, nil, %Telixir.Message{text: "Listing 6"}]} =
               Telixir.forward_messages(client, "@bob", [5, 999, 6], from: "@ana")

      assert {:ok, [%Telixir.Message{chat_id: -1_000_000_000_005, id: 1} = post]} =
               Telixir.forward_messages(client, "@listings", [7],
                 from: "@ana",
                 drop_captions: true
               )

      assert post.forwarded_from == nil

      assert [_partial, to_channel] = FakeTelegram.actions(fake, :"messages.forwardMessages")
      assert %{drop_author: true, drop_media_captions: true} = to_channel
    end

    test "errors: Telegram's, an unknown peer, and wrong arguments" do
      %{client: client} = setup_client()

      assert {:error, %Telixir.Error{code: 400, message: "MESSAGE_ID_INVALID"}} =
               Telixir.forward_messages(client, "@bob", [999], from: "@ana")

      assert {:error, %Telixir.Error{type: :peer_unknown}} =
               Telixir.forward_messages(client, 123_456, [1], from: "@ana")

      [ana_message] = Telixir.get_messages!(client, "@ana", [1])
      [bob_message] = Telixir.get_messages!(client, "@bob", [200])

      assert_raise ArgumentError, ~r/empty/, fn ->
        Telixir.forward_messages(client, "@bob", [])
      end

      assert_raise ArgumentError, ~r/needs from:/, fn ->
        Telixir.forward_messages(client, "@bob", [1])
      end

      assert_raise ArgumentError, ~r/one chat at a time/, fn ->
        Telixir.forward_messages(client, "me", [ana_message, bob_message])
      end

      assert_raise ArgumentError, ~r/from: is for ids/, fn ->
        Telixir.forward_messages(client, "me", [ana_message], from: "@ana")
      end

      assert_raise ArgumentError, ~r/positive integers/, fn ->
        Telixir.forward_messages(client, "me", [0], from: "@ana")
      end

      assert_raise ArgumentError, ~r/Telixir.Message structs of one chat/, fn ->
        Telixir.forward_messages(client, "me", [ana_message, 5])
      end

      assert_raise ArgumentError, ~r/schedule: expects a DateTime, got: "tomorrow"/, fn ->
        Telixir.forward_messages(client, "me", [1], from: "@ana", schedule: "tomorrow")
      end
    end

    test "forward_messages!/4 returns the copies, or raises" do
      %{client: client} = setup_client()

      assert [%Telixir.Message{chat_id: @bob, text: "Listing 5"}] =
               Telixir.forward_messages!(client, "@bob", [5], from: "@ana")

      assert_raise Telixir.Error, ~r/MESSAGE_ID_INVALID/, fn ->
        Telixir.forward_messages!(client, "@bob", [999], from: "@ana")
      end
    end
  end

  describe "messages known by chat and id (Telixir.message/4)" do
    test "pin, unpin, react, edit, reply and delete them; bangs raise" do
      %{client: client, fake: fake} = setup_client()
      :ok = await_sync(client)

      assert {:ok, %Telixir.Message{id: 3, chat_id: @ana, client: ^client} = message} =
               Telixir.message(client, "@ana", 3)

      assert Telixir.message!(client, @ana, 3, timeout: 5_000) == message
      assert Telixir.pin_message(message) == :ok
      assert Telixir.pin_message!(message, silent: true) == :ok
      assert Telixir.unpin_message(message) == :ok
      assert Telixir.unpin_message!(message, timeout: 5_000) == :ok
      assert Telixir.react(message, "👍") == :ok
      assert Telixir.react!(message, "🔥", big: true) == :ok

      assert [pin, silent, unpin, _unpin] =
               FakeTelegram.actions(fake, :"messages.updatePinnedMessage")

      assert %{peer: @ana_input, id: 3, unpin: false, silent: false} = pin
      assert %{silent: true} = silent
      assert %{unpin: true} = unpin

      assert [%{peer: @ana_input, msg_id: 3}, %{big: true}] =
               FakeTelegram.actions(fake, :"messages.sendReaction")

      assert {:ok, %Telixir.Message{id: 3, chat_id: @ana}} =
               Telixir.edit_message(message, "Moved")

      assert {:ok, %Telixir.Message{chat_id: @ana}} = Telixir.reply(message, "Seen")
      assert Telixir.delete_message(message) == :ok

      assert {:error, %Telixir.Error{type: :username_not_occupied}} =
               Telixir.message(client, "@nobody_here", 3)

      error = assert_raise Telixir.Error, fn -> Telixir.message!(client, "@nobody_here", 3) end
      assert Exception.message(error) =~ "no one has this username"

      assert_raise ArgumentError, ~r/positive integer/, fn ->
        Telixir.message(client, "@ana", 0)
      end

      assert_raise ArgumentError, fn -> Telixir.message(client, "@ana", 3, limit: 1) end
    end

    test "Telegram's error on the request itself comes back" do
      %{client: client, fake: fake} = setup_client()
      :ok = FakeTelegram.fail(fake.state, :"messages.updatePinnedMessage", [{400, "PIN_DENIED"}])
      message = Telixir.message!(client, "@ana", 3)

      assert {:error, %Telixir.Error{code: 400, message: "PIN_DENIED"}} =
               Telixir.pin_message(message)

      assert %Telixir.Message{id: 3, chat_id: @ana, text: "Moved"} =
               Telixir.edit_message!(message, "Moved", link_preview: false)
    end
  end

  describe "bangs of a message" do
    test "pin_message!/1, unpin_message!/1 and react!/2" do
      %{client: client, fake: fake} = setup_client()
      [message] = Telixir.get_messages!(client, "@ana", [3])

      assert Telixir.pin_message!(message) == :ok
      assert Telixir.unpin_message!(message) == :ok
      assert Telixir.react!(message, "👍") == :ok

      assert [%{unpin: false}, %{unpin: true}] =
               FakeTelegram.actions(fake, :"messages.updatePinnedMessage")

      assert [%{msg_id: 3}] = FakeTelegram.actions(fake, :"messages.sendReaction")

      :ok = FakeTelegram.fail(fake.state, :"messages.updatePinnedMessage", [{400, "PIN_DENIED"}])
      assert_raise Telixir.Error, ~r/PIN_DENIED/, fn -> Telixir.pin_message!(message) end
    end
  end

  describe "pinning" do
    test "pin and unpin: the requests, and the update reaches subscribers" do
      %{client: client, fake: fake} = setup_client()
      :ok = await_sync(client)
      :ok = Telixir.subscribe(client)
      [message] = Telixir.get_messages!(client, "@ana", [3])

      assert Telixir.pin_message(message, silent: true, for_me_only: true) == :ok
      assert Telixir.unpin_message(message) == :ok

      assert [pin, unpin] = FakeTelegram.actions(fake, :"messages.updatePinnedMessage")
      assert %{peer: @ana_input, id: 3, unpin: false, silent: true, pm_oneside: true} = pin
      assert %{unpin: true, silent: false, pm_oneside: false} = unpin

      assert_receive {:telixir_update, ^client, %{_: :updatePinnedMessages, pinned: true}, _}
      assert_receive {:telixir_update, ^client, %{_: :updatePinnedMessages, pinned: false}, _}
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)

      assert_raise ArgumentError, fn -> Telixir.unpin_message(message, silent: true) end
    end

    test "a message's pinned? flag" do
      raw =
        Defaults.object(:message, id: 1, peer_id: peer(@ana), pinned: true, date: 0)

      assert %Telixir.Message{pinned?: true} = Telixir.Message.from_tl(raw, %{}, :client, @me)

      assert %Telixir.Message{pinned?: false} =
               Telixir.Message.from_tl(%{raw | flags: []}, %{}, :c, @me)
    end
  end

  describe "Telixir.react/3" do
    test "emoji, several, custom, and none; the update reaches subscribers" do
      %{client: client, fake: fake} = setup_client()
      :ok = await_sync(client)
      :ok = Telixir.subscribe(client)
      [message] = Telixir.get_messages!(client, "@ana", [3])

      assert Telixir.react(message, "👍") == :ok
      assert Telixir.react(message, ["👍", {:custom, 5}], big: true) == :ok
      assert Telixir.react(message, nil) == :ok
      assert Telixir.react(message, []) == :ok

      assert [one, several, none, empty] = FakeTelegram.actions(fake, :"messages.sendReaction")
      assert %{peer: @ana_input, msg_id: 3, big: false} = one
      assert one.reaction == [%{_: :reactionEmoji, emoticon: "👍"}]
      assert several.big

      assert several.reaction == [
               %{_: :reactionEmoji, emoticon: "👍"},
               %{_: :reactionCustomEmoji, document_id: 5}
             ]

      # No reaction at all takes this account's off.
      assert Map.get(none, :reaction) == nil
      assert Map.get(empty, :reaction) == nil

      assert_receive {:telixir_update, ^client, %{_: :updateMessageReactions, msg_id: 3}, _}
    end

    test "wrong reactions raise; Telegram's refusal is an error" do
      %{client: client, fake: fake} = setup_client()
      [message] = Telixir.get_messages!(client, "@ana", [3])

      # Paid reactions (Telegram Stars) are another request.
      for wrong <- ["", 5, {:custom, "x"}, [:like], :paid, ["👍", :paid]] do
        assert_raise ArgumentError, ~r/a reaction is/, fn -> Telixir.react(message, wrong) end
      end

      :ok = FakeTelegram.fail(fake.state, :"messages.sendReaction", [{400, "REACTION_INVALID"}])

      assert {:error, %Telixir.Error{message: "REACTION_INVALID"}} = Telixir.react(message, "🦄")
    end

    test "a message's reactions, most first" do
      results = [
        reaction_count(%{_: :reactionEmoji, emoticon: "🔥"}, 1, nil),
        reaction_count(%{_: :reactionCustomEmoji, document_id: 5}, 4, nil),
        reaction_count(%{_: :reactionEmoji, emoticon: "👍"}, 3, 0),
        reaction_count(%{_: :reactionPaid}, 2, nil),
        reaction_count(%{_: :reactionEmpty}, 9, nil)
      ]

      # Paid ones are this account's when it's among the top reactors.
      top = [%{_: :messageReactor, my: true, count: 2}]
      reactions = %{_: :messageReactions, results: results, top_reactors: top, min: false}

      assert reactions_of(reactions) == [
               %{reaction: {:custom, 5}, count: 4, chosen?: false},
               %{reaction: "👍", count: 3, chosen?: true},
               %{reaction: :paid, count: 2, chosen?: true},
               %{reaction: "🔥", count: 1, chosen?: false}
             ]

      # A shared (min) copy leaves this account's choices out: unknown, not "not mine".
      shared = reactions_of(%{reactions | min: true})
      assert Enum.map(shared, & &1.chosen?) == [nil, nil, nil, nil]

      [_custom, _thumbs, paid, _fire] = reactions_of(%{reactions | top_reactors: nil})
      assert paid == %{reaction: :paid, count: 2, chosen?: false}
    end
  end

  describe "Telixir.mark_read/3" do
    test "a private chat and Saved Messages: the answer moves the pts, nothing is delivered" do
      %{client: client, fake: fake} = setup_client()
      :ok = await_sync(client)
      :ok = Telixir.subscribe(client)

      assert Telixir.mark_read(client, "@ana") == :ok
      assert Telixir.mark_read(client, "@ana", max_id: 3) == :ok
      assert Telixir.mark_read(client, "me") == :ok

      assert [all, some, me] = FakeTelegram.actions(fake, :"messages.readHistory")
      assert all == %{_: :"messages.readHistory", peer: @ana_input, max_id: 0}
      assert some.max_id == 3
      assert %{peer: %{_: :inputPeerSelf}} = me

      # The next update follows those pts: it comes at once, with no gap and no difference.
      _id = FakeTelegram.incoming(fake, @ana, "Thanks!")

      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage} = update, _}, 1_000
      assert update.message.message == "Thanks!"
      refute_received {:telixir_update, ^client, %{_: :pts_moved}, _}
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)
    end

    test "a channel, errors and a wrong max_id" do
      %{client: client, fake: fake} = setup_client()

      assert Telixir.mark_read(client, "@listings", max_id: 9) == :ok

      assert [%{channel: %{_: :inputChannel, channel_id: 5, access_hash: 50}, max_id: 9}] =
               FakeTelegram.actions(fake, :"channels.readHistory")

      :ok = FakeTelegram.fail(fake.state, :"messages.readHistory", [{400, "PEER_ID_INVALID"}])

      assert {:error, %Telixir.Error{message: "PEER_ID_INVALID"}} =
               Telixir.mark_read(client, "@ana")

      assert {:error, %Telixir.Error{type: :peer_unknown}} = Telixir.mark_read(client, 123_456)

      for wrong <- [-1, 2_147_483_648, "3", nil] do
        assert_raise ArgumentError, ~r/max_id/, fn ->
          Telixir.mark_read(client, "@ana", max_id: wrong)
        end
      end
    end
  end

  describe "chat actions" do
    test "send_action/4: each action, with progress for uploads; an unknown one raises" do
      %{client: client, fake: fake} = setup_client()

      assert Telixir.send_action(client, "@ana", :typing) == :ok
      assert Telixir.send_action(client, "@ana", :upload_photo) == :ok
      assert Telixir.send_action(client, "@ana", :cancel) == :ok

      assert [typing, photo, cancel] = FakeTelegram.actions(fake, :"messages.setTyping")
      assert %{peer: @ana_input, action: %{_: :sendMessageTypingAction}} = typing
      assert photo.action == %{_: :sendMessageUploadPhotoAction, progress: 0}
      assert cancel.action == %{_: :sendMessageCancelAction}

      assert_raise ArgumentError, ~r/unknown action :dancing/, fn ->
        Telixir.send_action(client, "@ana", :dancing)
      end

      for name <- Typing.actions() do
        assert Telixir.send_action(client, "@ana", name) == :ok
      end

      :ok = FakeTelegram.fail(fake.state, :"messages.setTyping", [{400, "USER_IS_BLOCKED"}])

      assert {:error, %Telixir.Error{message: "USER_IS_BLOCKED"}} =
               Telixir.send_action(client, "@ana", :typing)
    end

    test "typing/4: sent as the work starts, repeated while it runs, cancelled after" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, :done} =
               Telixir.typing(client, "@ana", fn -> Process.sleep(2_200) && :done end,
                 every: 1_000
               )

      # Sent at 0, 1 and 2 s; the cancel goes on its own, right after.
      typing = :sendMessageTypingAction
      cancel = :sendMessageCancelAction
      assert eventually(fn -> kinds(fake) == [typing, typing, typing, cancel] end)

      # Nothing more once it's over.
      Process.sleep(1_100)
      assert length(kinds(fake)) == 4
    end

    test "typing/4: the caller never waits on Telegram, not even on a flood wait" do
      %{client: client, fake: fake} = setup_client()
      errors = [{400, "USER_IS_BLOCKED"}, {420, "FLOOD_WAIT_20"}]
      :ok = FakeTelegram.fail(fake.state, :"messages.setTyping", errors)

      {micros, result} =
        :timer.tc(fn -> Telixir.typing(client, "@ana", fn -> Process.sleep(100) && 2 end) end)

      # The typing send failed, and the cancel sleeps through its flood wait elsewhere.
      assert result == {:ok, 2}
      assert micros < 1_000_000
      assert eventually(fn -> length(kinds(fake)) == 2 end)
    end

    test "typing/4: a caller killed mid-work takes its repeater along" do
      %{client: client, fake: fake} = setup_client()
      test = self()

      working = fn ->
        send(test, :working)
        Process.sleep(:infinity)
      end

      caller = spawn(fn -> Telixir.typing(client, "@ana", working, every: 1_000) end)

      assert_receive :working, 1_000
      assert eventually(fn -> kinds(fake) == [:sendMessageTypingAction] end)
      Process.exit(caller, :kill)

      Process.sleep(1_200)
      assert kinds(fake) == [:sendMessageTypingAction]
    end

    test "typing/4: a raise still cancels; another action; an unknown peer runs nothing" do
      %{client: client, fake: fake} = setup_client()

      boom = fn -> Process.sleep(100) && raise "boom" end

      assert_raise RuntimeError, "boom", fn ->
        Telixir.typing(client, "@ana", boom, action: :record_voice)
      end

      assert eventually(fn ->
               kinds(fake) == [:sendMessageRecordAudioAction, :sendMessageCancelAction]
             end)

      assert {:error, %Telixir.Error{type: :peer_unknown}} =
               Telixir.typing(client, 123_456, fn -> send(self(), :ran) end)

      refute_received :ran

      for every <- [0, 999, 5_501, :fast] do
        assert_raise ArgumentError, ~r/every:/, fn ->
          Telixir.typing(client, "@ana", fn -> send(self(), :ran) end, every: every)
        end
      end

      refute_received :ran

      # A failed send doesn't stop the work.
      :ok = FakeTelegram.fail(fake.state, :"messages.setTyping", [{400, "USER_IS_BLOCKED"}])
      assert {:ok, 2} = Telixir.typing(client, "@ana", fn -> 1 + 1 end)
    end
  end

  # --- helpers ----------------------------------------------------------------------------

  defp setup_client(extra \\ []) do
    ana = for id <- 1..150, do: message(@ana, id, "Listing #{id}")

    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: @me, password: nil}},
        directory: [
          FakeTelegram.directory_user(@ana, username: "Ana", first_name: "Ana"),
          FakeTelegram.directory_user(@bob, username: "bob"),
          FakeTelegram.directory_channel(5, username: "listings", title: "Listings")
        ],
        history: %{@ana => ana, @bob => [message(@bob, 200, "Hello")]},
        updates_state: %{pts: 1_000, qts: 0, seq: 0, date: 0}
      )

    name = {:actions_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts ++ extra}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    %{client: name, fake: fake}
  end

  defp message(chat_id, id, text) do
    Defaults.object(:message,
      id: id,
      peer_id: peer(chat_id),
      message: text,
      date: 1_700_000_000 + id,
      out: false
    )
  end

  defp peer(id), do: %{_: :peerUser, user_id: id}

  defp reactions_of(reactions) do
    raw =
      Defaults.object(:message,
        id: 1,
        peer_id: peer(@ana),
        date: 0,
        reactions: reactions
      )

    Telixir.Message.from_tl(raw, %{}, :client, @me).reactions
  end

  defp kinds(fake), do: for(%{action: %{_: kind}} <- FakeTelegram.actions(fake), do: kind)

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp reaction_count(reaction, count, chosen_order) do
    %{_: :reactionCount, reaction: reaction, count: count, chosen_order: chosen_order}
  end

  defp await_sync(name, attempts \\ 200) do
    [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, name})

    cond do
      :sys.get_state(engine).sync != nil -> :ok
      attempts == 0 -> flunk("the updates engine never synced")
      true -> Process.sleep(10) && await_sync(name, attempts - 1)
    end
  end
end
