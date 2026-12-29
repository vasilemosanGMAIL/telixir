defmodule Telixir.ConversationTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Conversations
  alias Telixir.Conversation
  alias Telixir.MTProto.FakeServer

  @phone "+99966 2 1234"

  defmodule Seen do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: text}, test) do
      send(test, {:handler, text})
      :ok
    end
  end

  setup do
    directory = [FakeTelegram.directory_user(7, username: "ana", first_name: "Ana")]

    fake =
      FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}}, directory: directory)

    name = {:conversation_client, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    start_supervised!({Telixir, opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    :ok = await_sync(name)
    %{client: name, fake: fake}
  end

  describe "waiting" do
    test "responses: kept when early, each once, in order, around sends", %{
      client: client,
      fake: fake
    } do
      assert {:ok, texts} =
               Telixir.conversation(client, "@ana", fn conv ->
                 FakeTelegram.incoming(fake, 7, "early")
                 question = Conversation.send_message!(conv, "Still free?")
                 assert %Telixir.Message{chat_id: 7, outgoing?: true} = question
                 FakeTelegram.incoming(fake, 7, "yes")
                 FakeTelegram.incoming(fake, 7, "come Thursday")

                 for _three <- 1..3, do: Conversation.get_response!(conv).text
               end)

      assert texts == ["early", "yes", "come Thursday"]
    end

    test "replies to a message; what doesn't match stays", %{client: client, fake: fake} do
      {:ok, _ana} = Telixir.get_chat(client, "@ana")

      {:ok, :done} =
        Telixir.conversation(client, 7, fn conv ->
          assert {:error, %Telixir.Error{type: :nothing_sent}} = Conversation.get_reply(conv)
          first = Conversation.send_message!(conv, "Viewing at 15:00?")
          second = Conversation.send_message!(conv, Telixir.Text.bold("Or 16:00?"))
          FakeTelegram.incoming(fake, 7, "about the first", reply_to: first.id)
          FakeTelegram.incoming(fake, 7, "16:00 is fine", reply_to: second.id)

          assert %Telixir.Message{text: "16:00 is fine"} = Conversation.get_reply!(conv)

          assert %Telixir.Message{text: "about the first"} =
                   Conversation.get_reply!(conv, to: first)

          assert {:error, %Telixir.Error{type: :timeout}} =
                   Conversation.get_response(conv, timeout: 50)

          :done
        end)
    end

    test "edits, reading, marking read", %{client: client, fake: fake} do
      {:ok, :done} =
        Telixir.conversation(client, "@ana", fn conv ->
          id = FakeTelegram.incoming(fake, 7, "3 rooms")
          FakeTelegram.incoming(fake, 7, "4 rooms", edit: id)

          assert %Telixir.Message{id: ^id, text: "4 rooms"} =
                   Conversation.get_edit!(conv, message: id)

          assert {:error, %Telixir.Error{type: :timeout}} =
                   Conversation.get_edit(conv, timeout: 50)

          assert {:error, %Telixir.Error{type: :nothing_sent}} = Conversation.wait_read(conv)
          sent = Conversation.send_message!(conv, "Noted")
          spawn(fn -> Process.sleep(50) && FakeTelegram.read_outbox(fake, 7, sent.id) end)
          assert :ok = Conversation.wait_read(conv)
          assert :ok = Conversation.wait_read(conv, message: sent)

          assert :ok = Conversation.mark_read(conv)
          assert :"messages.readHistory" in FakeTelegram.calls(fake.state)
          :done
        end)
    end

    test "in Saved Messages, what you send isn't a response", %{client: client, fake: fake} do
      {:ok, text} =
        Telixir.conversation(client, "me", fn conv ->
          assert :ok = Conversation.mark_read(conv)
          Conversation.send_message!(conv, "Type something on your phone")
          FakeTelegram.incoming(fake, 42, "typed on the phone")
          FakeTelegram.incoming(fake, 42, "and again", out: true)
          [Conversation.get_response!(conv).text, Conversation.get_response!(conv).text]
        end)

      assert text == ["typed on the phone", "and again"]
    end
  end

  describe "open and close" do
    test "bangs return the value, and raise once it's closed", %{client: client, fake: fake} do
      conv = Conversation.open!(client, "me")
      file = {:binary, "a", "a.txt"}

      assert %Telixir.Message{media: %Telixir.Document{}} =
               Conversation.send_document!(conv, file)

      assert %Telixir.Message{media: %Telixir.Photo{}} =
               Conversation.send_photo!(conv, {:binary, "p", "p.jpg"})

      assert [_one, _two] = Conversation.send_album!(conv, [{:document, file}, {:document, file}])

      sent = Conversation.send_message!(conv, "Read me")
      spawn(fn -> Process.sleep(50) && FakeTelegram.read_outbox(fake, 42, sent.id) end)
      assert Conversation.wait_read!(conv, message: sent) == :ok
      assert Conversation.mark_read!(conv, timeout: 5_000) == :ok
      assert_raise ArgumentError, fn -> Conversation.mark_read(conv, limit: 1) end

      :ok = Conversation.close(conv)

      for send <- [
            fn -> Conversation.send_photo!(conv, file) end,
            fn -> Conversation.send_document!(conv, file) end,
            fn -> Conversation.send_album!(conv, [file]) end,
            fn -> Conversation.wait_read!(conv) end,
            fn -> Conversation.mark_read!(conv) end
          ] do
        error = assert_raise Telixir.Error, send
        assert error.type == :conversation_closed
      end

      error = assert_raise Telixir.Error, fn -> Conversation.open!(client, "@nobody_here") end
      assert error.type == :username_not_occupied
    end

    test "without a function; media sent in it is its own", %{client: client, fake: fake} do
      assert {:ok, conv} = Conversation.open(client, "me")
      file = {:binary, "a", "a.txt"}

      assert {:ok, %Telixir.Message{media: %Telixir.Document{}}} =
               Conversation.send_document(conv, file)

      assert {:ok, %Telixir.Message{media: %Telixir.Photo{}}} =
               Conversation.send_photo(conv, {:binary, "p", "p.jpg"})

      assert {:ok, [_one, _two]} =
               Conversation.send_album(conv, [{:document, file}, {:document, file}])

      # In Saved Messages what it sent comes back; none of it is a response.
      FakeTelegram.incoming(fake, 42, "the answer")
      assert {:ok, %Telixir.Message{text: "the answer"}} = Conversation.get_response(conv)

      assert :ok = Conversation.close(conv)
      assert :ok = Conversation.close(conv)

      assert {:error, %Telixir.Error{type: :conversation_closed}} =
               Conversation.send_photo(conv, {:binary, "p", "p.jpg"})

      assert {:error, %Telixir.Error{type: :conversation_closed}} =
               Conversation.send_message(conv, "x")

      sends = length(FakeTelegram.sent(fake))

      assert {:error, %Telixir.Error{type: :conversation_closed}} =
               Conversation.send_album(conv, [file, file])

      assert {:error, %Telixir.Error{type: :conversation_closed}} =
               Conversation.send_document(conv, file)

      assert length(FakeTelegram.sent(fake)) == sends
    end
  end

  describe "handlers" do
    test "skip what a conversation takes, unless handlers: :also; raw subscribers get all",
         %{client: client, fake: fake} do
      start_supervised!({Seen, client: client, arg: self()})
      :ok = Telixir.subscribe(client)

      {:ok, _text} =
        Telixir.conversation(client, "@ana", fn conv ->
          FakeTelegram.incoming(fake, 7, "for the conversation")
          Conversation.get_response!(conv).text
        end)

      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage}, _entities}
      refute_receive {:handler, "for the conversation"}, 200

      {:ok, _text} =
        Telixir.conversation(
          client,
          "@ana",
          fn conv ->
            FakeTelegram.incoming(fake, 7, "for both")
            Conversation.get_response!(conv).text
          end,
          handlers: :also
        )

      assert_receive {:handler, "for both"}
      FakeTelegram.incoming(fake, 7, "after")
      assert_receive {:handler, "after"}
    end
  end

  describe "limits and errors" do
    test "one per chat; it ends with its function or its caller", %{client: client} do
      test = self()

      owner =
        spawn(fn ->
          Telixir.conversation(client, "@ana", fn conv ->
            send(test, {:conversation, conv})
            Process.sleep(:infinity)
          end)
        end)

      assert_receive {:conversation, conv}

      assert {:error, %Telixir.Error{type: :conversation_open}} =
               Telixir.conversation(client, "@ana", fn _conv -> :never end)

      Process.exit(owner, :kill)

      assert eventually(fn ->
               match?({:ok, :again}, Telixir.conversation(client, "@ana", fn _conv -> :again end))
             end)

      assert {:error, %Telixir.Error{type: :conversation_closed}} =
               Conversation.get_response(conv)

      assert {:error, %Telixir.Error{type: :conversation_closed}} = Conversation.mark_read(conv)
      assert {:error, %Telixir.Error{type: :conversation_closed}} = Conversation.get_reply(conv)
      assert {:error, %Telixir.Error{type: :conversation_closed}} = Conversation.wait_read(conv)
      assert_raise Telixir.Error, fn -> Conversation.get_edit!(conv) end
    end

    test "open?/1 sees its client's conversations only, and none once they end", %{
      client: client
    } do
      test = self()
      refute Conversations.open?(client)

      assert Telixir.conversation(client, "@ana", fn _conv ->
               send(test, {:open, Conversations.open?(client)})

               send(
                 test,
                 {:other, Conversations.open?({:other_client, make_ref()})}
               )

               :done
             end) == {:ok, :done}

      assert_received {:open, true}
      assert_received {:other, false}
      refute Conversations.open?(client)

      # A conversation whose process is killed leaves the registries too.
      owner =
        spawn(fn ->
          Telixir.conversation(client, "@ana", fn _conv ->
            send(test, :opened)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :opened
      assert Conversations.open?(client)
      Process.exit(owner, :kill)
      assert eventually(fn -> not Conversations.open?(client) end)
    end

    test "a raise in the function closes it too", %{client: client} do
      assert_raise RuntimeError, fn ->
        Telixir.conversation(client, "@ana", fn _conv -> raise "boom" end)
      end

      assert {:ok, :open} = Telixir.conversation(client, "@ana", fn _conv -> :open end)
    end

    test "total timeout and max messages", %{client: client, fake: fake} do
      # Long enough for a busy machine to start waiting before the time is up.
      {:ok, result} =
        Telixir.conversation(client, "@ana", fn conv -> Conversation.get_response(conv) end,
          total_timeout: 1_000
        )

      assert {:error, %Telixir.Error{type: :timeout, message: "the conversation's time is up"}} =
               result

      start_supervised!({Seen, client: client, arg: self()})

      {:ok, results} =
        Telixir.conversation(
          client,
          "@ana",
          fn conv ->
            FakeTelegram.incoming(fake, 7, "one")
            FakeTelegram.incoming(fake, 7, "two")
            Process.sleep(200)
            for _three <- 1..3, do: Conversation.get_response(conv, timeout: 100)
          end,
          max_messages: 1
        )

      # Past max_messages, the wait says so once; nothing is lost: "two" went to the handlers.
      assert [
               {:error, %Telixir.Error{type: :conversation_overflow}},
               {:ok, %{text: "one"}},
               {:error, %{type: :timeout}}
             ] =
               results

      assert_receive {:handler, "two"}
      refute_received {:handler, "one"}
    end

    test "overflow while waiting; edits keep the latest", %{client: client, fake: fake} do
      {:ok, {waited, edits}} =
        Telixir.conversation(
          client,
          "@ana",
          fn conv ->
            FakeTelegram.incoming(fake, 7, "kept")
            Process.sleep(100)
            parent = self()

            waiter =
              spawn(fn -> send(parent, {:edit, Conversation.get_edit(conv, message: 999)}) end)

            Process.sleep(50)
            FakeTelegram.incoming(fake, 7, "one too many")

            waited =
              receive do
                {:edit, result} -> result
              after
                2_000 -> :no_answer
              end

            _gone = waiter
            id = FakeTelegram.incoming(fake, 7, "draft", edit: 1)
            for text <- ["v2", "v3"], do: FakeTelegram.incoming(fake, 7, text, edit: id)
            Process.sleep(200)
            {waited, for(_two <- 1..2, do: Conversation.get_edit(conv, timeout: 100))}
          end,
          max_messages: 1
        )

      assert {:error, %Telixir.Error{type: :conversation_overflow}} = waited
      assert [{:ok, %{text: "v3"}}, {:error, %Telixir.Error{type: :timeout}}] = edits
    end

    test "one wait at a time; unread messages go back to the handlers at the end",
         %{client: client, fake: fake} do
      start_supervised!({Seen, client: client, arg: self()})

      {:ok, second} =
        Telixir.conversation(client, "@ana", fn conv ->
          parent = self()

          _first =
            spawn(fn -> send(parent, {:first, Conversation.get_response(conv, timeout: 500)}) end)

          Process.sleep(50)
          second = Conversation.get_response(conv, timeout: 100)
          assert_receive {:first, {:error, %Telixir.Error{type: :timeout}}}
          FakeTelegram.incoming(fake, 7, "left unread")
          Process.sleep(200)
          second
        end)

      assert {:error, %Telixir.Error{type: :wait_pending}} = second
      assert_receive {:handler, "left unread"}
    end

    test "bad peers and options", %{client: client} do
      assert {:error, %Telixir.Error{type: :peer_unknown}} =
               Telixir.conversation(client, 123, fn _conv -> :x end)

      for {opts, pattern} <- [
            {[handlers: :none], ~r/invalid :handlers/},
            {[timeout: 0], ~r/invalid :timeout/},
            {[total_timeout: -1], ~r/invalid :total_timeout/},
            {[max_messages: :lots], ~r/invalid :max_messages/},
            {[wait: 1], ~r/unknown keys/}
          ] do
        assert_raise ArgumentError, pattern, fn ->
          Telixir.conversation(client, 7, fn _conv -> :x end, opts)
        end
      end
    end
  end

  # The engine drops pushed updates until it has fetched where it starts (updates.getState).
  defp await_sync(name, attempts \\ 200) do
    [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, name})

    cond do
      :sys.get_state(engine).sync != nil -> :ok
      attempts == 0 -> flunk("the updates engine never synced")
      true -> Process.sleep(10) && await_sync(name, attempts - 1)
    end
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end
end
