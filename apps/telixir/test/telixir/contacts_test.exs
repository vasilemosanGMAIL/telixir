defmodule Telixir.ContactsTest do
  # Contacts, blocking, and searching chats and messages, against FakeTelegram over TCP: the
  # requests built, the answers read, and the checks made before anything is sent.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @bo 8

  setup do
    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: @me, password: nil}},
        directory: [
          FakeTelegram.directory_user(@me, first_name: "Me"),
          FakeTelegram.directory_user(@ana, username: "ana_visser", first_name: "Ana"),
          FakeTelegram.directory_user(@bo, username: "bo_homes", first_name: "Bo"),
          FakeTelegram.directory_channel(5, username: "listings", title: "Listings")
        ]
      )

    name = {:contacts_test, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    %{client: name, fake: fake}
  end

  describe "contacts" do
    test "lists them", %{client: client, fake: fake} do
      ana = user(@ana, "Ana", phone: "31612345678")
      contacts = [Defaults.object(:contact, user_id: @ana, mutual: false)]
      answer = %{_: :"contacts.contacts", contacts: contacts, saved_count: 0, users: [ana]}
      FakeTelegram.fail(fake.state, :"contacts.getContacts", [{:answer, answer}])

      assert {:ok, [%Telixir.User{id: @ana, phone: "31612345678"}]} = Telixir.get_contacts(client)

      FakeTelegram.fail(fake.state, :"contacts.getContacts", [{:answer, true}])
      assert {:error, %Telixir.Error{type: :protocol}} = Telixir.get_contacts(client)
    end

    test "adds them by phone, in order, nil for one not on Telegram", %{
      client: client,
      fake: fake
    } do
      imported = [Defaults.object(:importedContact, user_id: @ana, client_id: 0)]

      answer = %{
        _: :"contacts.importedContacts",
        imported: imported,
        popular_invites: [],
        retry_contacts: [],
        users: [user(@ana, "Ana")]
      }

      FakeTelegram.fail(fake.state, :"contacts.importContacts", [{:answer, answer}])

      contacts = [
        %Telixir.Contact{phone: "+31612345678", first_name: "Ana", last_name: "Visser"},
        %Telixir.Contact{phone: "+31687654321", first_name: "Bo"}
      ]

      assert [%Telixir.User{id: @ana}, nil] = Telixir.add_contacts!(client, contacts)

      assert %{contacts: [first, second]} = request(fake, :"contacts.importContacts")
      assert %{client_id: 0, phone: "+31612345678", last_name: "Visser"} = first
      assert %{client_id: 1, first_name: "Bo", last_name: ""} = second

      FakeTelegram.fail(fake.state, :"contacts.importContacts", [{:answer, true}])

      assert {:error, %Telixir.Error{type: :protocol}} =
               Telixir.add_contacts(client, [hd(contacts)])

      for bad <- [
            %Telixir.Contact{phone: "", first_name: "Ana"},
            %Telixir.Contact{phone: "+31"},
            "+31"
          ] do
        assert_raise ArgumentError, ~r/a contact is a %Telixir.Contact\{\}/, fn ->
          Telixir.add_contacts(client, [bad])
        end
      end

      # A plain map shows its phone in inspect/1, so the error doesn't inspect it.
      plain = %{phone: "+31698765432", first_name: "Ana"}
      error = catch_error(Telixir.add_contacts(client, [hd(contacts), plain]))
      assert Exception.message(error) =~ "number 2 isn't"
      refute Exception.message(error) =~ "698765432"
    end

    test "deletes them, and refuses what isn't a user", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"contacts.deleteContacts", [
        {:answer, %{_: :updates, updates: [], users: [], chats: [], date: 1, seq: 0}}
      ])

      assert :ok = Telixir.delete_contacts!(client, ["@ana_visser", "@bo_homes"])

      assert %{id: [%{user_id: @ana}, %{user_id: @bo}]} =
               request(fake, :"contacts.deleteContacts")

      assert {:error, %Telixir.Error{type: :peer_invalid}} =
               Telixir.delete_contacts(client, ["@listings"])

      assert {:error, %Telixir.Error{}} = Telixir.delete_contacts(client, ["@nobody_here"])
    end

    test "blocks and unblocks", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"contacts.block", [{:answer, true}])
      FakeTelegram.fail(fake.state, :"contacts.unblock", [{:answer, true}])

      assert :ok = Telixir.block(client, "@bo_homes")
      assert %{id: %{_: :inputPeerUser, user_id: @bo}} = request(fake, :"contacts.block")
      assert :ok = Telixir.unblock(client, "@bo_homes")
      assert %{id: %{user_id: @bo}} = request(fake, :"contacts.unblock")

      FakeTelegram.fail(fake.state, :"contacts.block", [{400, "PEER_ID_INVALID"}])
      assert {:error, %Telixir.Error{type: :peer_id_invalid}} = Telixir.block(client, "@bo_homes")

      FakeTelegram.fail(fake.state, :"contacts.block", [{:answer, true}])
      FakeTelegram.fail(fake.state, :"contacts.unblock", [{400, "PEER_ID_INVALID"}])
      assert :ok = Telixir.block!(client, "@bo_homes")
      assert_raise Telixir.Error, fn -> Telixir.unblock!(client, "@bo_homes") end
    end
  end

  describe "search_chats/3" do
    test "your own chats first, then public ones, each once", %{client: client, fake: fake} do
      channel = FakeTelegram.directory_channel(5, username: "listings", title: "Listings")
      group = Defaults.object(:chat, id: 9, title: "Family", participants_count: 2, date: 1)

      found = %{
        _: :"contacts.found",
        my_results: [%{_: :peerUser, user_id: @ana}, %{_: :peerChat, chat_id: 9}],
        results: [%{_: :peerChannel, channel_id: 5}, %{_: :peerUser, user_id: @ana}],
        users: [user(@ana, "Ana")],
        chats: [channel, group, %{_: :chatEmpty, id: 3}]
      }

      FakeTelegram.fail(fake.state, :"contacts.search", [{:answer, found}])

      assert [
               %Telixir.User{id: @ana},
               %Telixir.Chat{type: :group},
               %Telixir.Chat{title: "Listings"}
             ] =
               Telixir.search_chats!(client, "utrecht", limit: 5)

      assert %{q: "utrecht", limit: 5} = request(fake, :"contacts.search")

      FakeTelegram.fail(fake.state, :"contacts.search", [{:answer, true}])
      assert {:error, %Telixir.Error{type: :protocol}} = Telixir.search_chats(client, "utrecht")

      assert_raise ArgumentError, ~r/limit: expected 1 to 100/, fn ->
        Telixir.search_chats(client, "x", limit: 0)
      end
    end
  end

  describe "search_messages/3" do
    test "pages on from the last message's rate, chat and id", %{client: client, fake: fake} do
      first = %{
        _: :"messages.messagesSlice",
        count: 3,
        next_rate: 77,
        messages: [message(30, @ana, "3 rooms"), message(20, @bo, "3 rooms, garden")],
        topics: [],
        chats: [],
        users: [user(@ana, "Ana"), user(@bo, "Bo")]
      }

      last = %{
        _: :"messages.messages",
        messages: [message(10, @ana, "3 rooms?")],
        topics: [],
        chats: [],
        users: [user(@ana, "Ana")]
      }

      FakeTelegram.fail(fake.state, :"messages.searchGlobal", [{:answer, first}, {:answer, last}])

      texts = for message <- search(client, "3 rooms", chats: :users), do: message.text
      assert texts == ["3 rooms", "3 rooms, garden", "3 rooms?"]

      assert [one, two] = requests(fake, :"messages.searchGlobal")
      assert %{q: "3 rooms", offset_rate: 0, offset_id: 0, users_only: true} = one
      assert %{offset_peer: %{_: :inputPeerEmpty}} = one
      assert %{offset_rate: 77, offset_id: 20, offset_peer: %{user_id: @bo}} = two
    end

    test "the limit, the chat kinds and the checks", %{client: client, fake: fake} do
      page = %{
        _: :"messages.messagesSlice",
        count: 9,
        next_rate: 5,
        messages: [message(30, @ana, "a"), message(20, @ana, "b")],
        topics: [],
        chats: [],
        users: [user(@ana, "Ana")]
      }

      FakeTelegram.fail(fake.state, :"messages.searchGlobal", [{:answer, page}])
      assert [%Telixir.Message{text: "a"}] = search(client, "x", limit: 1)
      assert %{limit: 1} = request(fake, :"messages.searchGlobal")

      for {kind, flag} <- [groups: :groups_only, channels: :broadcasts_only] do
        empty = %{_: :"messages.messages", messages: [], topics: [], chats: [], users: []}
        FakeTelegram.fail(fake.state, :"messages.searchGlobal", [{:answer, empty}])
        assert [] = search(client, "x", chats: kind)
        assert %{^flag => true} = request(fake, :"messages.searchGlobal")
      end

      assert search(client, "x", limit: 0) == []

      FakeTelegram.fail(fake.state, :"messages.searchGlobal", [{:answer, true}])
      assert_raise Telixir.Error, fn -> search(client, "x") end

      FakeTelegram.fail(fake.state, :"messages.searchGlobal", [{400, "SEARCH_QUERY_EMPTY"}])
      assert_raise Telixir.Error, fn -> search(client, "x") end

      assert_raise ArgumentError, ~r/needs some text/, fn ->
        Telixir.search_messages(client, "")
      end

      assert_raise ArgumentError, ~r/limit/, fn ->
        Telixir.search_messages(client, "x", limit: -1)
      end

      assert_raise ArgumentError, ~r/chats/, fn ->
        Telixir.search_messages(client, "x", chats: :x)
      end
    end
  end

  defp user(id, first_name, fields \\ []),
    do: FakeTelegram.directory_user(id, [first_name: first_name] ++ fields)

  defp message(id, from, text) do
    Defaults.object(:message,
      id: id,
      peer_id: %{_: :peerUser, user_id: from},
      from_id: %{_: :peerUser, user_id: from},
      message: text,
      date: 1_700_000_000
    )
  end

  defp requests(fake, method),
    do: for({^method, request} <- FakeTelegram.requests(fake), do: request)

  defp request(fake, method) do
    all = requests(fake, method)
    List.last(all)
  end

  defp search(client, query, opts \\ []) do
    stream = Telixir.search_messages(client, query, opts)
    Enum.to_list(stream)
  end
end
