defmodule Telixir.MessagesTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Peers
  alias Telixir.MTProto.FakeServer
  alias Telixir.Storage.Memory
  alias Telixir.TL.Defaults

  doctest Telixir.Peer
  doctest Telixir.Chat
  doctest Telixir.Message

  @phone "+99966 2 1234"
  @ana_phone "99966201"

  defp directory do
    [
      FakeTelegram.directory_user(7, username: "Ana", phone: @ana_phone, first_name: "Ana"),
      FakeTelegram.directory_user(8, username: "bob", usernames: []),
      FakeTelegram.directory_channel(5, username: "news"),
      FakeTelegram.directory_channel(6, title: "Agents", megagroup: true, broadcast: false),
      Defaults.object(:chat, id: 9, title: "Viewing team")
    ]
  end

  describe "send_message/4" do
    test "to a username: asked once, then from the cache" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, %Telixir.Message{} = message} =
               Telixir.send_message(client, "@ana", "Viewing at 15:00?")

      assert %{chat_id: 7, text: "Viewing at 15:00?", outgoing?: true, client: ^client} = message
      assert message.sender_id == 42

      assert {:ok, _again} = Telixir.send_message(client, "t.me/ANA", "Still on?")
      assert resolve_calls(fake) == 1

      assert [%{peer: %{_: :inputPeerUser, user_id: 7, access_hash: 70}} | _rest] =
               FakeTelegram.sent(fake)
    end

    test "to a phone, an id, a user and me" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, %Telixir.Message{chat_id: 7}} =
               Telixir.send_message(client, "+99966-201", "Hi")

      assert {:ok, %Telixir.Message{chat_id: 7}} = Telixir.send_message(client, 7, "Hi again")
      {:ok, ana} = Telixir.get_chat(client, 7)
      assert {:ok, %Telixir.Message{chat_id: 7}} = Telixir.send_message(client, ana, "And again")
      # Saved Messages: Telegram says out: false (as the fake does); the message is ours.
      assert {:ok, %Telixir.Message{chat_id: 42, sender_id: 42, outgoing?: true}} =
               Telixir.send_message(client, "me", "Note to self")

      sent = FakeTelegram.sent(fake)
      peers = Enum.map(sent, & &1.peer._)
      assert peers == [:inputPeerUser, :inputPeerUser, :inputPeerUser, :inputPeerSelf]
      refute inspect(ana) =~ @ana_phone
    end

    test "to a channel: the whole message, with its chat" do
      %{client: client} = setup_client()

      assert {:ok, %Telixir.Message{} = post} =
               Telixir.send_message(client, "https://t.me/news", "New listing")

      assert %Telixir.Message{id: 1, chat_id: -1_000_000_000_005, text: "New listing"} = post
      assert %Telixir.Chat{type: :channel, username: "news", title: "Channel 5"} = post.chat
      assert post.sender_id == nil
      assert post.date == DateTime.from_unix!(1_700_000_000)
    end

    test "options reach the request; a reply goes to the message's chat" do
      %{client: client, fake: fake} = setup_client()
      at = ~U[2030-01-01 10:00:00Z]

      {:ok, first} =
        Telixir.send_message(client, "@ana", "One",
          silent: true,
          link_preview: false,
          schedule: at,
          entities: [%{_: :messageEntityBold, offset: 0, length: 3}]
        )

      assert {:ok, %Telixir.Message{reply_to_id: id, chat_id: 7}} = Telixir.reply(first, "Two")
      assert id == first.id

      [one, two] = FakeTelegram.sent(fake)
      assert %{silent: true, no_webpage: true, schedule_date: 1_893_492_000} = one
      assert [%{_: :messageEntityBold}] = one.entities
      assert %{reply_to: %{_: :inputReplyToMessage, reply_to_msg_id: ^id}} = two
    end

    test "formatted: a Telixir.Text, a parsed string, typed entities, a mention" do
      %{client: client, fake: fake} = setup_client()
      {:ok, _ana} = Telixir.get_chat(client, "@ana")
      name = "snake_case **Ana**"

      text =
        Telixir.Text.concat(["Hi ", Telixir.Text.bold(name), " ", Telixir.Text.mention("you", 7)])

      assert {:ok, %Telixir.Message{} = message} = Telixir.send_message(client, "@ana", text)
      assert message.text == text.text
      assert message.entities == text.entities

      assert {:ok, %Telixir.Message{text: "Found 2"}} =
               Telixir.send_message(client, "@ana", "**Found** 2", parse_mode: :markdown)

      assert {:ok, %Telixir.Message{text: "x & y"}} =
               Telixir.send_message(client, "@ana", "<i>x</i> &amp; y", parse_mode: :html)

      bold = %Telixir.Entity{type: :bold, offset: 0, length: 1}
      assert {:ok, _plain} = Telixir.send_message(client, "@ana", "a_b", entities: [bold])

      [formatted, markdown, html, typed] = FakeTelegram.sent(fake)
      assert formatted.message == "Hi snake_case **Ana** you"

      assert [
               %{_: :messageEntityBold, offset: 3, length: 18},
               %{
                 _: :inputMessageEntityMentionName,
                 user_id: %{_: :inputUser, user_id: 7, access_hash: 70}
               }
             ] = formatted.entities

      assert [%{_: :messageEntityBold, offset: 0, length: 5}] = markdown.entities
      assert [%{_: :messageEntityItalic}] = html.entities
      assert [%{_: :messageEntityBold}] = typed.entities
    end

    test "formatting errors" do
      %{client: client, fake: fake} = setup_client()

      assert {:error, %Telixir.Error{type: :invalid_markup}} =
               Telixir.send_message(client, "@ana", "**oops", parse_mode: :markdown)

      assert {:error, %Telixir.Error{type: :peer_unknown, message: message}} =
               Telixir.send_message(client, "@ana", Telixir.Text.mention("who", 404))

      assert message =~ "user 404, mentioned in the text"
      assert FakeTelegram.sent(fake) == []

      assert_raise ArgumentError, ~r/carries its entities/, fn ->
        Telixir.send_message(client, "@ana", Telixir.Text.new("x"), parse_mode: :html)
      end

      assert_raise ArgumentError, ~r/not both/, fn ->
        Telixir.send_message(client, "@ana", "x", parse_mode: :html, entities: [])
      end

      assert_raise ArgumentError, ~r/invalid :parse_mode/, fn ->
        Telixir.send_message(client, "@ana", "x", parse_mode: :md)
      end

      assert_raise ArgumentError, ~r/Telixir.Entity structs/, fn ->
        Telixir.send_message(client, "@ana", "x", entities: [:bold])
      end
    end

    test "a retry sends the same random id, so Telegram can drop the repeat" do
      %{client: client, fake: fake} = setup_client()
      FakeTelegram.fail(fake.state, :"messages.sendMessage", [{420, "FLOOD_WAIT_1"}])

      assert {:ok, %Telixir.Message{}} = Telixir.send_message(client, "@ana", "Once")
      assert [first, second] = FakeTelegram.sent(fake)
      assert first.random_id == second.random_id
    end

    test "bad peers and options" do
      %{client: client} = setup_client()

      assert {:error, %Telixir.Error{type: :peer_unknown, message: message}} =
               Telixir.send_message(client, 123_456, "Hi")

      assert message =~ "user 123456"

      assert {:error, %Telixir.Error{type: :peer_invalid}} =
               Telixir.send_message(client, "a b", "Hi")

      assert {:error, %Telixir.Error{type: :peer_invalid}} =
               Telixir.send_message(client, "+12", "Hi")

      assert {:error, %Telixir.Error{type: :peer_invalid}} =
               Telixir.send_message(client, nil, "Hi")

      assert {:error, %Telixir.Error{type: :username_not_occupied}} =
               Telixir.send_message(client, "@nobody_here", "Hi")

      assert {:error, %Telixir.Error{type: :phone_not_occupied}} =
               Telixir.send_message(client, "+99966 9 0000", "Hi")

      assert_raise ArgumentError, ~r/unknown keys \[:silently\]/, fn ->
        Telixir.send_message(client, "@ana", "Hi", silently: true)
      end

      assert_raise ArgumentError, ~r/invalid :schedule/, fn ->
        Telixir.send_message(client, "@ana", "Hi", schedule: "tomorrow")
      end

      assert_raise Telixir.Error, fn -> Telixir.send_message!(client, 123_456, "Hi") end
      assert %Telixir.Message{} = Telixir.send_message!(client, "@ana", "Hi")
      sent = Telixir.send_message!(client, "@ana", "Hi")
      assert %Telixir.Message{} = Telixir.reply!(sent, "Yes")
    end

    test "a client that isn't logged in can't send to me" do
      fake = FakeTelegram.start()
      client = start_client(client_opts(fake, []))

      assert {:error, %Telixir.Error{type: :unauthorized}} =
               Telixir.send_message(client, "me", "Hi")

      assert {:error, %Telixir.Error{type: :not_started}} =
               Telixir.send_message(:no_client, "me", "Hi")
    end
  end

  describe "delete_messages/4" do
    test "ids and messages, 100 per request; the deletion reaches subscribers" do
      %{client: client, fake: fake} = setup_client()
      :ok = await_sync(client)
      :ok = Telixir.subscribe(client)
      {:ok, message} = Telixir.send_message(client, "@ana", "Viewing at 15:00?")
      others = Enum.to_list(1_000..1_149)

      assert {:ok, 151} = Telixir.delete_messages(client, "@ana", [message, message.id | others])

      assert [%{revoke: true, id: first}, %{revoke: true, id: second}] =
               FakeTelegram.deleted(fake)

      assert {length(first), length(second)} == {100, 51}
      assert hd(first) == message.id

      # The engine applies each answer as a deletion (its pts, no extra fetch).
      assert_receive {:telixir_update, ^client, %{_: :updateDeleteMessages, messages: ^first}, _}
      assert_receive {:telixir_update, ^client, %{_: :updateDeleteMessages, messages: ^second}, _}
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)
    end

    test "in a channel, only for me, one message, none, and errors" do
      %{client: client, fake: fake} = setup_client()

      assert {:ok, 2} = Telixir.delete_messages(client, "@news", [1, 2])
      assert Telixir.delete_messages!(client, "@ana", [3], revoke: false) == 1
      {:ok, message} = Telixir.send_message(client, "@ana", "Typo")
      assert Telixir.delete_message(message) == :ok
      assert Telixir.delete_messages(client, "@ana", []) == {:ok, 0}

      assert [channel, only_mine, one] = FakeTelegram.deleted(fake)

      assert %{
               _: :"channels.deleteMessages",
               channel: %{_: :inputChannel, channel_id: 5},
               id: [1, 2]
             } = channel

      assert only_mine == %{_: :"messages.deleteMessages", revoke: false, id: [3]}
      assert one == %{_: :"messages.deleteMessages", revoke: true, id: [message.id]}

      :ok =
        FakeTelegram.fail(fake.state, :"messages.deleteMessages", [{400, "MESSAGE_ID_INVALID"}])

      assert {:error, %Telixir.Error{code: 400, message: "MESSAGE_ID_INVALID"}} =
               Telixir.delete_messages(client, "@ana", [4])

      assert_raise ArgumentError, ~r/expected message ids/, fn ->
        Telixir.delete_messages(client, "@ana", ["4"])
      end
    end
  end

  describe "get_chat/3" do
    test "users, channels, supergroups and basic groups" do
      %{client: client} = setup_client()

      assert {:ok, %Telixir.User{id: 7, first_name: "Ana"}} = Telixir.get_chat(client, "@ana")
      assert {:ok, %Telixir.User{id: 42}} = Telixir.get_chat(client, "me")
      assert {:ok, %Telixir.Chat{type: :channel, id: news}} = Telixir.get_chat(client, "@news")
      assert {:ok, %Telixir.Chat{type: :channel}} = Telixir.get_chat(client, news)

      {:ok, %Telixir.Chat{} = news_chat} = Telixir.get_chat(client, news)

      assert {:ok, %Telixir.Message{chat_id: ^news}} =
               Telixir.send_message(client, news_chat, "Hi")

      # A supergroup only known by id: not in the cache yet.
      assert {:error, %Telixir.Error{type: :peer_unknown}} =
               Telixir.get_chat(client, -1_000_000_000_006)

      assert %Telixir.Chat{type: :group, title: "Viewing team", id: -9} =
               Telixir.get_chat!(client, -9)

      assert_raise Telixir.Error, fn -> Telixir.get_chat!(client, -8) end
    end
  end

  describe "the peer cache" do
    test "keeps full peers over min ones, follows username changes, and marks changes once" do
      peers = Peers.new()
      ana = %{_: :user, id: 7, access_hash: 70, username: "Ana", phone: "1"}

      :ok = Peers.store(peers, %{users: [ana], chats: []})
      assert_received :peers_changed

      assert [%Telixir.Storage.Peer{id: 7, usernames: ["Ana"], phone: "1"} = saved] =
               Peers.take_changed(peers)

      refute inspect(saved) =~ "phone"

      # The same row again, or a min one, changes nothing.
      min = Map.merge(ana, %{access_hash: 71, min: true})
      :ok = Peers.store(peers, %{users: [ana, min], chats: []})
      assert Peers.take_changed(peers) == []
      assert Peers.access_hash(peers, {:user, 7}) == {:ok, 70}

      # Ana takes a new name; "ana" is free again, and another user may take it.
      renamed = Map.merge(ana, %{username: nil, usernames: [usernames("Ana2", true)]})
      :ok = Peers.store(peers, %{users: [renamed], chats: []})
      assert_received :peers_changed
      assert Peers.username(peers, "ana") == :error
      assert Peers.username(peers, "ana2") == {:ok, {:user, 7}}
      assert Peers.phone(peers, "1") == {:ok, {:user, 7}}
      assert Peers.phone(peers, "2") == :error
      assert [%Telixir.Storage.Peer{usernames: ["Ana2"]}] = Peers.take_changed(peers)

      # Loaded peers aren't changes.
      Peers.load(peers, [%Telixir.Storage.Peer{type: :channel, id: 5, access_hash: 50}])
      assert Peers.take_changed(peers) == []
      assert {:ok, %{_: :inputPeerChannel}} = Peers.input_peer(peers, {:channel, 5})
      refute_received :peers_changed
    end

    test "is saved when the client stops, loaded when it starts, and cleared on logout" do
      agent = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      fake = FakeTelegram.start(accounts: accounts(), directory: directory())
      opts = client_opts(fake, storage: {Memory, agent: agent})

      first = start_client(opts)
      {:ok, _user} = Telixir.login(first, phone: @phone, code: "22222")
      {:ok, _message} = Telixir.send_message(first, "@ana", "Hi")
      {:ok, _chat} = Telixir.get_chat(first, "@news")
      :ok = stop_supervised(opts[:name])

      assert {:ok, saved} = Memory.load_peers(agent)
      keys = Enum.map(saved, &{&1.type, &1.id})
      assert Enum.sort(keys) == [{:channel, 5}, {:user, 7}]

      second = start_client(opts)

      assert {:ok, %Telixir.Message{chat_id: 7}} =
               Telixir.send_message(second, 7, "From the cache")

      assert {:ok, %Telixir.Message{}} = Telixir.send_message(second, "@ana", "Also")
      assert resolve_calls(fake) == 2

      :ok = Telixir.log_out(second)
      assert Memory.load_peers(agent) == {:ok, []}
      assert {:error, %Telixir.Error{}} = Telixir.send_message(second, 7, "Gone")
    end

    test "changes are saved every 30 s at most" do
      agent = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      %{client: client} = setup_client(storage: {Memory, agent: agent})
      {:ok, _message} = Telixir.send_message(client, "@ana", "Hi")

      {:ok, %{session: _session}} = Client.session(client, 1_000)
      [{engine, _table}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, client})
      send(engine, :save_peers)

      assert eventually(fn -> match?({:ok, [_ana]}, Memory.load_peers(agent)) end)
    end
  end

  describe "Telixir.Storage.File peers" do
    @describetag :tmp_dir
    test "put, load and clear, encrypted with the session key", %{tmp_dir: dir} do
      path = Path.join(dir, "a.session")
      key = :crypto.strong_rand_bytes(32)
      {:ok, storage} = Telixir.Storage.File.init(path: path, key: key)
      ana = %Telixir.Storage.Peer{type: :user, id: 7, access_hash: 70, phone: @ana_phone}
      news = %Telixir.Storage.Peer{type: :channel, id: 5, access_hash: 50, usernames: ["news"]}

      assert Telixir.Storage.File.load_peers(storage) == {:ok, []}
      assert Telixir.Storage.File.put_peers(storage, [ana]) == :ok
      assert Telixir.Storage.File.put_peers(storage, [news, %{ana | access_hash: 71}]) == :ok
      {:ok, loaded} = Telixir.Storage.File.load_peers(storage)
      assert Enum.sort_by(loaded, & &1.id) == [news, %{ana | access_hash: 71}]
      refute File.read!(path <> ".peers") =~ @ana_phone

      {:ok, other} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))
      assert Telixir.Storage.File.load_peers(other) == {:error, :decrypt_failed}

      assert Telixir.Storage.File.clear_peers(storage) == :ok
      assert Telixir.Storage.File.clear_peers(storage) == :ok
      assert Telixir.Storage.File.load_peers(storage) == {:ok, []}
    end
  end

  defp resolve_calls(fake) do
    fake.state
    |> FakeTelegram.calls()
    |> Enum.count(&(&1 == :"contacts.resolveUsername"))
  end

  defp usernames(name, active?),
    do: %{_: :username, username: name, active: active?, editable: true, deletable: false}

  defp eventually(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp accounts, do: %{@phone => %{id: 42, password: nil}}

  defp setup_client(extra \\ []) do
    fake = FakeTelegram.start(accounts: accounts(), directory: directory())
    client = start_client(client_opts(fake, extra))
    {:ok, _user} = Telixir.login(client, phone: @phone, code: "22222")
    %{client: client, fake: fake}
  end

  defp client_opts(fake, extra) do
    base = [
      name: {:messages_client, make_ref()},
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    Keyword.merge(base, extra)
  end

  defp start_client(opts) do
    {:ok, _pid} = start_supervised({Telixir, opts}, id: opts[:name])
    opts[:name]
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
