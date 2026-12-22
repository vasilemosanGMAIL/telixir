defmodule Telixir.UpdatesTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Lookup
  alias Telixir.Client.Peers
  alias Telixir.Client.Resolver
  alias Telixir.Client.Updates
  alias Telixir.Client.Updates.Fetcher
  alias Telixir.Client.Upload
  alias Telixir.MTProto.FakeDC
  alias Telixir.MTProto.FakeServer
  alias Telixir.Storage.Memory
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @code "22222"
  @channel 500
  @hash 5_000_001

  describe "delivery" do
    test "updates reach every subscriber once, in order; reordered ones need no difference" do
      %{client: client, fake: fake} = logged_in()
      :ok = subscriber(client)
      :ok = Telixir.subscribe(client)

      push(fake, 1)
      push(fake, 3)
      push(fake, 2)

      for id <- [1, 2, 3] do
        assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, message: %{id: ^id}},
                        _e},
                       2_000
      end

      assert_receive {:other, [1, 2, 3]}
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)

      # A duplicate is dropped.
      push(fake, 3)
      refute_receive {:telixir_update, _client, _update, _entities}, 300
    end

    test "updates come on the main session, not on the session that last sent a file part" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      # The file parts go on the home DC's media session, which opened with
      # invokeWithoutUpdates: Telegram sends it no updates, even when it spoke last.
      file = {:binary, :crypto.strong_rand_bytes(1_000), "a.bin"}
      assert {:ok, %{size: 1_000}} = Upload.upload(client, file, [])
      push(fake, 1)

      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, message: %{id: 1}}, _e},
                     2_000
    end

    test "a short message from someone the cache doesn't know is fetched with its user" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      ana = Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana")

      FakeTelegram.script_difference(fake, [
        %{difference([message(1)], %{pts: 1, qts: 0, seq: 0, date: 10}) | users: [ana]}
      ])

      short = %{
        _: :updateShortMessage,
        id: 1,
        user_id: 7,
        message: "m1",
        pts: 1,
        pts_count: 1,
        date: 0
      }

      FakeTelegram.push_updates(fake, Defaults.object(:updateShortMessage, short))

      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, message: %{id: 1}},
                      %{users: [_ana]}},
                     2_000

      assert :"updates.getDifference" in FakeTelegram.calls(fake.state)
      # Ana can be answered now: her access hash is in the cache.
      assert {:ok, {%{_: :inputPeerUser, access_hash: 70}, 7}} =
               Resolver.resolve(client, 7, 1_000)

      # Known now: her next short message applies at once.
      short2 = %{short | id: 2, message: "m2", pts: 2}
      FakeTelegram.push_updates(fake, Defaults.object(:updateShortMessage, short2))

      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, message: %{id: 2}}, _e},
                     2_000

      calls = FakeTelegram.calls(fake.state)
      assert Enum.count(calls, &(&1 == :"updates.getDifference")) == 1
    end

    test "a gap that doesn't fill is caught up with updates.getDifference" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      :ok = TelemetryCapture.attach(client)

      FakeTelegram.script_difference(fake, [
        difference([message(2), message(3)], %{pts: 3, qts: 0, seq: 0, date: 10})
      ])

      push(fake, 1)
      push(fake, 3)

      assert ids(3) == [1, 2, 3]
      assert :"updates.getDifference" in FakeTelegram.calls(fake.state)
      refute_receive {:telixir_update, _client, _update, _entities}, 300

      assert_received {:telemetry, [:telixir, :updates, :gap], %{count: 1}, %{scopes: [:common]}}

      assert_received {:telemetry, [:telixir, :updates, :difference], %{system_time: _time},
                       %{client: ^client, scope: :common}}
    end

    # A difference is one answer for many messages; each is delivered on its own, and a
    # subscriber that keeps one must not keep the whole difference (Telixir.TL.Binary copies long
    # strings out of it).
    test "a message kept from a difference holds its own text, not the difference" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      long = fn id -> "m#{id} " <> String.duplicate("x", 300) end

      messages =
        for id <- 2..50 do
          %{message(id) | message: long.(id)}
        end

      FakeTelegram.script_difference(fake, [
        difference(messages, %{pts: 50, qts: 0, seq: 0, date: 10})
      ])

      push(fake, 1)
      push(fake, 50)

      delivered =
        for _n <- 1..50 do
          assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, message: message},
                          _e},
                         2_000

          message
        end

      assert Enum.map(delivered, & &1.id) == Enum.to_list(1..50)
      assert :"updates.getDifference" in FakeTelegram.calls(fake.state)

      for %{id: id, message: text} <- delivered, id > 1 do
        assert text == long.(id)
        assert :binary.referenced_byte_size(text) == byte_size(text)
      end
    end

    test "results of requests move the sequence too, so the next push applies at once; own sends arrive as messages" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      send_message = %{
        _: :"messages.sendMessage",
        peer: %{_: :inputPeerChat, chat_id: 9},
        message: "x",
        random_id: 1
      }

      assert {:ok, %{_: :updateShortSentMessage, pts: 1}} = Telixir.invoke(client, send_message)
      # Rebuilt from the request: subscribers see our own send as a new message.
      assert_receive {:telixir_update, ^client, %{_: :updateNewMessage, pts: 1, message: message},
                      _e},
                     2_000

      assert %{id: 1, flags: [:out], message: "x", peer_id: %{_: :peerChat, chat_id: 9}} = message

      push(fake, 2)
      assert ids(1) == [2]
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)
    end

    test "updatesTooLong and a new server session both catch up" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      FakeTelegram.push_updates(fake, %{_: :updatesTooLong})
      await_calls(fake, :"updates.getDifference", 1)

      new_session = %{_: :new_session_created, first_msg_id: 1, unique_id: 2, server_salt: 3}
      FakeTelegram.push_updates(fake, new_session)
      await_calls(fake, :"updates.getDifference", 2)
    end

    test "a difference that's too long continues from the pts it gives" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      FakeTelegram.script_difference(fake, [
        %{_: :"updates.differenceTooLong", pts: 50},
        difference([message(51)], %{pts: 51, qts: 0, seq: 0, date: 10})
      ])

      FakeTelegram.push_updates(fake, %{_: :updatesTooLong})
      assert ids(1) == [51]
      assert count_calls(fake, :"updates.getDifference") == 2
      assert count_calls(fake, :"updates.getState") == 1

      push(fake, 52)
      assert ids(1) == [52]
    end

    test "a difference waiting out a flood wait doesn't block the engine; updates held meanwhile follow it once" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      # The difference first hits FLOOD_WAIT_1: its task sleeps a second and asks again.
      FakeTelegram.fail(fake.state, :"updates.getDifference", [{420, "FLOOD_WAIT_1"}])

      FakeTelegram.script_difference(fake, [
        difference([message(1), message(2)], %{pts: 2, qts: 0, seq: 0, date: 10})
      ])

      FakeTelegram.push_updates(fake, %{_: :updatesTooLong})
      await_calls(fake, :"updates.getDifference", 1)

      # Meanwhile the engine answers at once, and holds what arrives.
      [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, client})
      %{fetcher: fetcher} = :sys.get_state(engine, 200)
      assert Fetcher.busy?(fetcher)
      push(fake, 2)
      push(fake, 3)
      refute_receive {:telixir_update, _client, _update, _entities}, 300

      assert ids(3) == [1, 2, 3]
      refute_receive {:telixir_update, _client, _update, _entities}, 300
    end

    test "bytes that don't decode as an update are caught up with a difference" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      fake_dc = Agent.get(fake.state, & &1.fake_dc)
      :ok = FakeDC.push(fake_dc, <<0xDEADBEEF::little-32, 0::64>>)
      await_calls(fake, :"updates.getDifference", 1)
    end

    test "subscribing twice delivers once" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      :ok = Telixir.subscribe(client)
      push(fake, 1)
      assert ids(1) == [1]
      refute_receive {:telixir_update, _client, _update, _entities}, 300
    end

    test "unsubscribe stops delivery; a subscriber that exits is forgotten" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      :ok = Telixir.subscribe(client)
      :ok = Telixir.unsubscribe(client)
      push(fake, 1)
      refute_receive {:telixir_update, _client, _update, _entities}, 300

      {pid, ref} = spawn_monitor(fn -> Telixir.subscribe(client) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      push(fake, 2)
      refute_receive {:telixir_update, _client, _update, _entities}, 300
    end

    test "subscriptions survive an engine restart" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, client})
      ref = Process.monitor(engine)
      Process.exit(engine, :kill)
      assert_receive {:DOWN, ^ref, :process, ^engine, :killed}
      # Killed before its first save, the restarted engine starts again from updates.getState.
      await_calls(fake, :"updates.getState", 2)
      :ok = Updates.await_synced(client)

      push(fake, 1)
      assert ids(1) == [1]
    end
  end

  describe "persistence" do
    test "a restarted client resumes from storage with a difference, not a new state" do
      storage = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      opts = client_opts(fake, storage: {Memory, agent: storage})

      first = start_client(opts)
      {:ok, _user} = Telixir.login(first, phone: @phone, code: @code)
      :ok = Updates.await_synced(first)
      :ok = Telixir.subscribe(first)
      push(fake, 1)
      push(fake, 2)
      assert ids(2) == [1, 2]

      # Stopping saves where the engine stands.
      :ok = stop_supervised(opts[:name])
      assert %Telixir.Storage.Data{updates: %{pts: 2}} = Agent.get(storage, & &1.data)

      # What was missed while stopped reaches a subscriber that was there before the start.
      FakeTelegram.script_difference(fake, [
        difference([message(3)], %{pts: 3, qts: 0, seq: 0, date: 10})
      ])

      :ok = Telixir.subscribe(opts[:name])
      second = start_client(opts)
      assert ids(1) == [3]
      assert count_calls(fake, :"updates.getState") == 1

      push(fake, 4)
      assert ids(1) == [4]
      assert second == opts[:name]
    end

    test "logging out forgets where the engine stood" do
      storage = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      %{client: client, fake: fake} = logged_in(storage: {Memory, agent: storage})
      :ok = Telixir.subscribe(client)
      push(fake, 1)
      assert ids(1) == [1]

      :ok = Telixir.log_out(client)
      assert %Telixir.Storage.Data{updates: nil, user_id: nil} = Agent.get(storage, & &1.data)
      push(fake, 2)
      refute_receive {:telixir_update, _client, _update, _entities}, 300

      # A save that was already on its way doesn't bring the old position back.
      :ok = Client.save_updates_state(client, %{pts: 1, qts: 0, seq: 0, date: 0})
      assert %Telixir.Storage.Data{updates: nil} = Agent.get(storage, & &1.data)
    end
  end

  describe "channels" do
    test "posts apply in order per channel; a gap is filled with updates.getChannelDifference" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      FakeTelegram.script_channel_difference(fake, [
        channel_difference([channel_message(2), channel_message(3)], 3)
      ])

      push_post(fake, 1)
      push_post(fake, 3)

      assert post_ids(3) == [1, 2, 3]
      assert :"updates.getChannelDifference" in FakeTelegram.calls(fake.state)
      refute :"updates.getDifference" in FakeTelegram.calls(fake.state)
      refute_receive {:telixir_update, _client, _update, _entities}, 300
    end

    test "updateChannelTooLong fetches that channel's difference at once" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)
      push_post(fake, 1)
      assert post_ids(1) == [1]

      FakeTelegram.script_channel_difference(fake, [channel_difference([channel_message(2)], 2)])
      too_long = %{_: :updateChannelTooLong, channel_id: @channel}
      FakeTelegram.push_updates(fake, %{_: :updateShort, update: too_long, date: 0})
      assert post_ids(1) == [2]
    end

    test "many channels with news are all caught up (four at a time)" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      {updates, chats} =
        Enum.unzip(
          for id <- 601..606 do
            chat = Defaults.object(:channel, id: id, access_hash: id * 3, title: "c")
            {%{_: :updateChannelTooLong, channel_id: id, pts: 10}, chat}
          end
        )

      container = %{_: :updates, updates: updates, users: [], chats: chats, date: 0, seq: 0}
      FakeTelegram.push_updates(fake, container)

      await_calls(fake, :"updates.getChannelDifference", 6)
      refute_receive {:telixir_update, _client, _update, _entities}, 200
    end

    test "a channel that can't be caught up is dropped, delivering what waited" do
      %{client: client, fake: fake} = logged_in()
      :ok = Telixir.subscribe(client)

      # No access hash: nothing to ask with.
      push_post(fake, 1, [])
      push_post(fake, 3, [])
      assert post_ids(2) == [1, 3]
      refute :"updates.getChannelDifference" in FakeTelegram.calls(fake.state)

      # A channel the account can't read any more.
      FakeTelegram.fail(fake.state, :"updates.getChannelDifference", [{400, "CHANNEL_PRIVATE"}])
      push_post(fake, 5)
      push_post(fake, 7)
      assert post_ids(2) == [5, 7]
      assert :"updates.getChannelDifference" in FakeTelegram.calls(fake.state)
    end

    test "channel positions are saved and restored; the peer cache is readable and per login" do
      storage = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      opts = client_opts(fake, storage: {Memory, agent: storage})

      first = start_client(opts)
      {:ok, _user} = Telixir.login(first, phone: @phone, code: @code)
      :ok = Updates.await_synced(first)
      :ok = Telixir.subscribe(first)
      push_post(fake, 1)
      push_post(fake, 2)
      assert post_ids(2) == [1, 2]

      {:ok, peers} = Lookup.peers(first)
      assert Peers.access_hash(peers, {:channel, @channel}) == {:ok, @hash}

      :ok = stop_supervised(opts[:name])

      assert %Telixir.Storage.Data{updates: %{channels: %{@channel => 2}}} =
               Agent.get(storage, & &1.data)

      second = start_client(opts)
      :ok = Telixir.subscribe(second)
      await_calls(fake, :"updates.getDifference", 1)
      push_post(fake, 2)
      push_post(fake, 3)
      assert post_ids(1) == [3]
      refute_receive {:telixir_update, _client, _update, _entities}, 300

      # The channel's access hash was saved too: after the restart, a gap in it is caught up.
      assert %Telixir.Storage.Data{updates: %{channel_hashes: %{@channel => @hash}}} =
               Agent.get(storage, & &1.data)

      FakeTelegram.script_channel_difference(fake, [
        channel_difference([channel_message(4), channel_message(5)], 5)
      ])

      push_post(fake, 5, [])
      assert post_ids(2) == [4, 5]

      {:ok, restarted} = Lookup.peers(second)
      :ok = Telixir.log_out(second)
      # The engine handles the logout notice after log_out/2 returns.
      :ok = Telixir.subscribe(second)
      assert Peers.access_hash(restarted, {:channel, @channel}) == :error

      assert {:error, %Telixir.Error{type: :not_started}} =
               Lookup.peers(:no_such_client)
    end
  end

  # --- helpers ---------------------------------------------------------------------------------

  defp channel_chat,
    do: Defaults.object(:channel, id: @channel, access_hash: @hash, title: "channel")

  defp channel_message(id) do
    peer = %{_: :peerChannel, channel_id: @channel}
    Defaults.object(:message, id: id, peer_id: peer, message: "c#{id}")
  end

  defp push_post(fake, pts, chats \\ [channel_chat()]) do
    update = %{_: :updateNewChannelMessage, message: channel_message(pts), pts: pts, pts_count: 1}
    updates = %{_: :updates, updates: [update], users: [], chats: chats, date: 0, seq: 0}
    FakeTelegram.push_updates(fake, updates)
  end

  defp post_ids(count) do
    for _n <- 1..count do
      assert_receive {:telixir_update, _client,
                      %{_: :updateNewChannelMessage, message: %{id: id}}, _entities},
                     2_000

      id
    end
  end

  defp channel_difference(messages, pts) do
    %{
      _: :"updates.channelDifference",
      final: true,
      pts: pts,
      new_messages: messages,
      other_updates: [],
      users: [],
      chats: [channel_chat()]
    }
  end

  defp logged_in(extra \\ []) do
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
    client = start_client(client_opts(fake, extra))
    {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
    # The engine starts from updates.getState once the client is logged in, and drops what's
    # pushed before it has the answer.
    :ok = Updates.await_synced(client)
    %{client: client, fake: fake}
  end

  # A second subscriber that reports the first three message ids it gets.
  defp subscriber(client) do
    test = self()

    spawn_link(fn ->
      :ok = Telixir.subscribe(client)
      send(test, {:other, for(_n <- 1..3, do: receive_id())})
    end)

    # Subscribing is a call: give it a moment before the first push.
    Process.sleep(50)
  end

  defp receive_id do
    receive do
      {:telixir_update, _client, %{message: %{id: id}}, _entities} -> id
    end
  end

  defp ids(count) do
    for _n <- 1..count do
      assert_receive {:telixir_update, _client, %{_: :updateNewMessage, message: %{id: id}}, _e},
                     2_000

      id
    end
  end

  defp push(fake, pts) do
    update = %{_: :updateNewMessage, message: message(pts), pts: pts, pts_count: 1}
    FakeTelegram.push_updates(fake, %{_: :updateShort, update: update, date: 0})
  end

  defp message(id) do
    Defaults.object(:message,
      id: id,
      peer_id: %{_: :peerUser, user_id: 7},
      message: "m#{id}"
    )
  end

  defp difference(messages, state) do
    %{
      _: :"updates.difference",
      new_messages: messages,
      new_encrypted_messages: [],
      other_updates: [],
      users: [],
      chats: [],
      state: Map.merge(%{_: :"updates.state", unread_count: 0}, state)
    }
  end

  defp await_calls(fake, method, count, attempts \\ 200) do
    seen = count_calls(fake, method)

    cond do
      seen >= count -> :ok
      attempts == 0 -> flunk("#{method} was called #{seen} times, expected #{count}")
      true -> Process.sleep(10) && await_calls(fake, method, count, attempts - 1)
    end
  end

  defp count_calls(fake, method) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == method))
  end

  defp client_opts(fake, extra) do
    base = [
      name: {:updates_test, make_ref()},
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
end
