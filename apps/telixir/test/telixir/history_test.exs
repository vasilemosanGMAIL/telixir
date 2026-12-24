defmodule Telixir.HistoryTest do
  # History, search, dialogs, messages by id and input peers, against FakeTelegram over TCP.
  use ExUnit.Case, async: true

  alias Telixir.Client.Dialogs.Page
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  doctest Telixir.Dialog

  @phone "+99966 2 1234"
  @me 42
  @ana 7
  @group -9
  @channel -1_000_000_000_005
  @ana_input %{_: :inputPeerUser, user_id: 7, access_hash: 70}

  describe "Telixir.input_peer/3" do
    test "any peer form, from the cache or asked once" do
      %{client: client, fake: fake} = setup_client([])

      assert {:ok, @ana_input} = Telixir.input_peer(client, "@ana")
      assert Telixir.input_peer!(client, @ana) == @ana_input
      assert {:ok, %{_: :inputPeerSelf}} = Telixir.input_peer(client, "me")

      assert {:ok, %{_: :inputPeerChannel, channel_id: 5, access_hash: 50}} =
               Telixir.input_peer(client, "@listings")

      assert calls(fake, :"contacts.resolveUsername") == 2
      assert {:error, %Telixir.Error{type: :peer_unknown}} = Telixir.input_peer(client, 123_456)
    end
  end

  describe "Telixir.invoke/3, checked before it's sent" do
    test "a misspelled field, a missing one, a struct for a peer: ArgumentError, nothing sent" do
      %{client: client, fake: fake} = setup_client([])
      {:ok, ana} = Telixir.get_chat(client, "@ana")
      # By method: the client asks for updates.getState on its own, at any moment after login.
      assert {calls(fake, :"contacts.resolveUsername"), calls(fake, :"messages.getHistory")} ==
               {1, 0}

      request = history(@ana_input)
      {_limit, rest} = Map.pop(request, :limit)
      misspelled = Map.put(rest, :limt, 5)

      assert_raise ArgumentError, ~r/has no field :limt \(did you mean :limit\?\)/, fn ->
        Telixir.invoke(client, misspelled)
      end

      assert_raise ArgumentError,
                   "Telixir.invoke/3: contacts.resolveUsername needs :username",
                   fn ->
                     Telixir.invoke!(client, %{_: :"contacts.resolveUsername"})
                   end

      with_struct = %{history(@ana_input) | peer: ana}

      assert_raise ArgumentError,
                   ~r/Telixir.User isn't a TL object \(for a peer: Telixir.input_peer/,
                   fn ->
                     Telixir.invoke(client, with_struct)
                   end

      assert {calls(fake, :"contacts.resolveUsername"), calls(fake, :"messages.getHistory")} ==
               {1, 0}

      assert {:ok, %{messages: [_one | _more]}} = Telixir.invoke(client, history(@ana_input))
    end
  end

  describe "Telixir.get_messages/4" do
    test "in the order asked, nil for none, and never another chat's message with that id" do
      %{client: client} = setup_client([])

      # Ids are the account's for private chats: 103 is the group's, not Ana's.
      assert {:ok,
              [%Telixir.Message{id: 102, text: "ana 102"}, nil, %Telixir.Message{id: 101}, nil]} =
               Telixir.get_messages(client, "@ana", [102, 999, 101, 103])

      assert {:ok, []} = Telixir.get_messages(client, "@ana", [])
      assert_raise ArgumentError, fn -> Telixir.get_messages(client, "@ana", [0]) end
      assert_raise ArgumentError, fn -> Telixir.get_messages(client, "@ana", [2_147_483_648]) end
      assert_raise ArgumentError, fn -> Telixir.get_messages(client, "@ana", 101) end
    end

    test "a channel's own ids, and more than 100 at once" do
      %{client: client, fake: fake} = setup_client([])
      messages = Telixir.get_messages!(client, "@listings", Enum.to_list(1..150))

      assert length(messages) == 150
      assert Enum.count(messages, & &1) == 120
      assert %Telixir.Message{chat_id: @channel, text: "post 120"} = Enum.at(messages, 119)
      assert calls(fake, :"channels.getMessages") == 2
    end
  end

  describe "Telixir.stream_messages/3" do
    test "the whole history, newest first, in pages of 100 asked as it's read" do
      %{client: client, fake: fake} = setup_client([])
      stream = Telixir.stream_messages(client, "@listings")
      assert calls(fake, :"messages.getHistory") == 0

      assert ids(stream) == Enum.to_list(120..1//-1)
      # 100, 20, then an empty page: a channel's answer never says it's complete.
      assert calls(fake, :"messages.getHistory") == 3
    end

    test "short pages mid-history don't end it; a private chat's complete answer does" do
      %{client: client, fake: fake} = setup_client(page_cap: 30)
      assert ids(Telixir.stream_messages(client, "@listings")) == Enum.to_list(120..1//-1)

      before = calls(fake, :"messages.getHistory")
      assert [102, 101] = ids(Telixir.stream_messages(client, "@ana"))
      assert calls(fake, :"messages.getHistory") == before + 1
    end

    test "the limit counts messages, not deleted ones Telegram lists as empty" do
      %{client: client} = setup_client([])
      assert [203, 201] = ids(Telixir.stream_messages(client, "@empty", limit: 2))
    end

    test "limit, offset_id, min_id and max_id" do
      %{client: client, fake: fake} = setup_client([])

      assert [120, 119, 118] = ids(Telixir.stream_messages(client, "@listings", limit: 3))
      assert calls(fake, :"messages.getHistory") == 1
      assert [50, 49] = ids(Telixir.stream_messages(client, "@listings", offset_id: 51, limit: 2))
      assert [12, 11] = ids(Telixir.stream_messages(client, "@listings", min_id: 10, max_id: 13))

      # Taking from the stream asks only what's needed.
      before = calls(fake, :"messages.getHistory")
      stream = Telixir.stream_messages(client, "@listings")
      assert [_one, _two] = Enum.take(stream, 2)
      assert calls(fake, :"messages.getHistory") == before + 1
    end

    test "search, and a private chat" do
      %{client: client} = setup_client([])
      # "post 11" is in posts 110 to 119 too: newest first.
      expected =
        for id <- [119, 118, 117, 116, 115, 114, 113, 112, 111, 110, 11], do: "post #{id}"

      found = Telixir.stream_messages(client, "@listings", search: "post 11")
      assert Enum.map(found, & &1.text) == expected

      private = Telixir.stream_messages(client, "@ana")

      assert [%Telixir.Message{chat_id: @ana, text: "ana 102", sender_id: @ana} | _rest] =
               Enum.to_list(private)
    end

    test "an empty chat, a peer that can't be resolved, bad options" do
      %{client: client} = setup_client([])
      nobody = Telixir.stream_messages(client, "@nobody")
      assert Enum.to_list(nobody) == []

      stream = Telixir.stream_messages(client, 123_456)
      assert_raise Telixir.Error, ~r/isn't in the peer cache/, fn -> Enum.to_list(stream) end

      too_big = 2_147_483_648

      invalid = [
        limit: -1,
        offset_id: :latest,
        offset_id: too_big,
        search: 5,
        search: "",
        timeout: 0
      ]

      for {name, value} <- invalid do
        assert_raise ArgumentError, ~r/#{name}: not a valid value/, fn ->
          Telixir.stream_messages(client, "@ana", [{name, value}])
        end
      end
    end

    # The page comes over MTProto, is decrypted, then decoded in the caller (Telixir.TL.Binary
    # copies long strings out of it): a message kept afterwards doesn't keep its page.
    test "a message kept from a page holds its own text, not the page" do
      post = fn id -> "post #{id} " <> String.duplicate("x", 300) end
      %{client: client} = setup_client(post: post)

      [%Telixir.Message{id: 120, text: text, raw: raw} | _more] =
        client
        |> Telixir.stream_messages("@listings", limit: 100)
        |> Enum.to_list()

      assert text == post.(120)
      assert :binary.referenced_byte_size(text) == byte_size(text)
      assert :binary.referenced_byte_size(raw.message) == byte_size(raw.message)
    end
  end

  describe "Telixir.stream_dialogs/2" do
    test "every chat once, pinned first, with its chat and latest message, in pages" do
      chats = for n <- 1..150, do: {1_000 + n, "chat #{n}"}
      %{client: client, fake: fake} = setup_client(many_chats: chats, pinned: [1_001])

      stream = Telixir.stream_dialogs(client)
      dialogs = Enum.to_list(stream)
      chat_ids = Enum.map(dialogs, & &1.chat_id)

      assert length(chat_ids) == length(Enum.uniq(chat_ids))
      assert %Telixir.Dialog{chat_id: 1_001, pinned?: true} = hd(dialogs)
      # The 150 chats, Ana, user 8, the group and the channel.
      assert length(dialogs) == 154
      assert calls(fake, :"messages.getDialogs") == 2

      channel = Enum.find(dialogs, &(&1.chat_id == @channel))

      assert %Telixir.Dialog{
               chat: %Telixir.Chat{title: "Listings"},
               message: %Telixir.Message{id: 120}
             } =
               channel

      ana = Enum.find(dialogs, &(&1.chat_id == @ana))

      assert %Telixir.Dialog{chat: %Telixir.User{first_name: "Ana"}, message: %{text: "ana 102"}} =
               ana
    end

    test "a page whose last chat came without its latest message goes on from the one before" do
      chats = for n <- 1..150, do: {1_000 + n, "chat #{n}"}
      # By recency, chat 1_052 is the last of the first page (after the pinned 1_001).
      %{client: client} = setup_client(many_chats: chats, pinned: [1_001], missing_tops: [1_052])

      chat_ids_stream = Telixir.stream_dialogs(client)
      chat_ids = Enum.map(chat_ids_stream, & &1.chat_id)
      assert length(chat_ids) == 154
      assert length(chat_ids) == length(Enum.uniq(chat_ids))
    end

    test "the main list, the archive, or both; the archive's folder entry is never a chat" do
      %{client: client} = setup_client(archived: [@group])

      main_stream = Telixir.stream_dialogs(client)
      main = Enum.map(main_stream, & &1.chat_id)
      refute @group in main
      assert @ana in main

      archive = Telixir.stream_dialogs(client, archived: true)
      assert [%Telixir.Dialog{chat_id: @group, archived?: true}] = Enum.to_list(archive)

      both_stream = Telixir.stream_dialogs(client, archived: :all)
      both = Enum.map(both_stream, & &1.chat_id)
      assert @group in both and @ana in both

      # The folder entry tops the main list's first page: a limit of 1 still gives a chat.
      one = Telixir.stream_dialogs(client, limit: 1)
      assert [%Telixir.Dialog{chat_id: chat_id}] = Enum.to_list(one)
      assert chat_id != @group
    end

    test "an empty archive streams nothing" do
      %{client: client} = setup_client([])
      archive = Telixir.stream_dialogs(client, archived: true)
      assert Enum.to_list(archive) == []
    end

    test "a chat twice in one page is given once" do
      user = Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana")
      top = message(@ana, 102, "ana 102")

      dialog =
        Defaults.object(:dialog,
          peer: top.peer_id,
          top_message: 102,
          unread_count: 0,
          unread_mentions_count: 0
        )

      page = %{dialogs: [dialog, dialog], messages: [top], users: [user], chats: []}

      assert {[%Telixir.Dialog{chat_id: @ana}], seen} =
               Page.dialogs(page, MapSet.new(), :client, @me)

      assert MapSet.to_list(seen) == [@ana]
    end

    test "limit, and bad options" do
      %{client: client, fake: fake} = setup_client([])
      two = Telixir.stream_dialogs(client, limit: 2)
      assert [_first, _second] = Enum.to_list(two)
      assert calls(fake, :"messages.getDialogs") == 1

      assert_raise ArgumentError, ~r/archived: not a valid value/, fn ->
        Telixir.stream_dialogs(client, archived: :yes)
      end
    end
  end

  defp setup_client(opts) do
    many = Keyword.get(opts, :many_chats, [])
    fake_opts = Keyword.take(opts, [:pinned, :archived, :missing_tops, :page_cap])

    base = [
      accounts: %{@phone => %{id: @me, password: nil}},
      directory: directory(many),
      history: history_of(many, Keyword.get(opts, :post, &"post #{&1}"))
    ]

    fake = FakeTelegram.start(base ++ fake_opts)

    %{client: start_client(fake), fake: fake}
  end

  defp history_of(many, post) do
    chats = for {id, text} <- many, into: %{}, do: {id, [message(id, 10_000 + id, text)]}

    Map.merge(chats, %{
      @ana => [message(@ana, 101, "ana 101"), message(@ana, 102, "ana 102")],
      # Deleted message 202 is listed as messageEmpty, as Telegram can.
      8 => [
        message(8, 201, "one"),
        %{_: :messageEmpty, id: 202, peer_id: peer(8)},
        message(8, 203, "three")
      ],
      @group => [message(@group, 103, "group 103")],
      @channel => for(id <- 1..120, do: message(@channel, id, post.(id)))
    })
  end

  defp directory(many) do
    known = [
      FakeTelegram.directory_user(7, username: "Ana", first_name: "Ana"),
      FakeTelegram.directory_user(8, username: "empty"),
      FakeTelegram.directory_user(9, username: "nobody"),
      FakeTelegram.directory_channel(5, username: "listings", title: "Listings"),
      Defaults.object(:chat, id: 9, title: "Viewing team")
    ]

    known ++ for {id, _text} <- many, do: FakeTelegram.directory_user(id)
  end

  defp start_client(fake) do
    name = {:history_test, make_ref()}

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
    name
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

  defp peer(id) when id > 0, do: %{_: :peerUser, user_id: id}
  defp peer(id) when id > -1_000_000_000_000, do: %{_: :peerChat, chat_id: -id}
  defp peer(id), do: %{_: :peerChannel, channel_id: -id - 1_000_000_000_000}

  defp history(peer) do
    %{
      _: :"messages.getHistory",
      peer: peer,
      offset_id: 0,
      offset_date: 0,
      add_offset: 0,
      limit: 5,
      max_id: 0,
      min_id: 0,
      hash: 0
    }
  end

  defp ids(stream), do: Enum.map(stream, & &1.id)

  defp calls(fake, method) do
    all = FakeTelegram.calls(fake.state)
    Enum.count(all, &(&1 == method))
  end
end
