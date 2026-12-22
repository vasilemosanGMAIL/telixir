defmodule Telixir.Client.UpdatesTest.TellingStorage do
  # Defined before the tests: they run (async) as soon as their module is, before the rest
  # of this file compiles. Telixir.Storage.Memory that tells the test which save it got.
  @moduledoc false
  @behaviour Telixir.Storage

  alias Telixir.Storage.Memory

  @impl Telixir.Storage
  def init(opts), do: {:ok, {Keyword.fetch!(opts, :test), Keyword.fetch!(opts, :agent)}}

  @impl Telixir.Storage
  def load({_test, agent}), do: Memory.load(agent)

  @impl Telixir.Storage
  def save({test, agent}, data) do
    send(test, {:saved, :save, data.updates})
    Memory.save(agent, data)
  end

  @impl Telixir.Storage
  def save_progress({test, agent}, data) do
    send(test, {:saved, :save_progress, data.updates})
    Memory.save(agent, data)
  end
end

defmodule Telixir.Client.UpdatesTest do
  # The engine's await_synced/2 and its idle timer, against FakeTelegram.
  use ExUnit.Case, async: true

  alias Telixir.Client.Lookup
  alias Telixir.Client.Updates
  alias Telixir.Client.Updates.Fetcher
  alias Telixir.Client.Updates.Held
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @code "22222"
  @idle 15 * 60 * 1000

  describe "await_synced/2" do
    test "times out before the engine knows where updates stand, then answers at once" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake)

      # Logged out: the engine has no sync until a login.
      assert Updates.await_synced(client, 50) == :timeout

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      assert Updates.await_synced(client, 2_000) == :ok
      assert Updates.await_synced(client, 100) == :ok
      assert Updates.await_synced(client, 100) == :ok
    end

    test "callers that gave up aren't kept while the engine waits for a login" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake)

      for _attempt <- 1..20 do
        assert Updates.await_synced(client, 1) == :timeout
      end

      Process.sleep(5)
      assert Updates.await_synced(client, 1) == :timeout

      # Only the last one's deadline may not have passed yet when it came.
      engine = engine(client)
      assert [_last] = :sys.get_state(engine).sync_waiters

      waiter = Task.async(fn -> Updates.await_synced(client, :infinity) end)
      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      assert Task.await(waiter, 5_000) == :ok
      assert :sys.get_state(engine).sync_waiters == []
    end
  end

  describe "the idle timer" do
    test "after 15 quiet minutes the engine catches up with updates.getDifference" do
      %{client: client} = logged_in()
      engine = engine(client)
      :ok = await_idle(engine)
      :ok = TelemetryCapture.attach(client)

      long_ago = System.monotonic_time(:millisecond) - @idle - 1_000
      :sys.replace_state(engine, &%{&1 | active_at: long_ago})
      send(engine, :idle)

      assert_receive {:telemetry, [:telixir, :updates, :difference], _measurements,
                      %{scope: :common}},
                     2_000

      assert %{idle_timer: nil} = :sys.get_state(engine)
    end

    test "fired early, it waits for the rest of the quiet period" do
      %{client: client, fake: fake} = logged_in()
      engine = engine(client)
      :ok = await_idle(engine)
      before = count_calls(fake, :"updates.getDifference")

      now = System.monotonic_time(:millisecond)
      :sys.replace_state(engine, &%{&1 | active_at: now})
      %{idle_timer: old} = :sys.get_state(engine)
      send(engine, :idle)

      assert %{idle_timer: timer} = :sys.get_state(engine)
      assert is_reference(timer) and timer != old
      left = Process.read_timer(timer)
      assert left > @idle - 60_000
      assert count_calls(fake, :"updates.getDifference") == before
    end
  end

  describe "the periodic save" do
    test "goes through save_progress/2; nothing new, no save; stopping saves with save/2" do
      agent = start_supervised!(%{id: :storage, start: {Telixir.Storage.Memory, :start_link, []}})
      storage = {Telixir.Client.UpdatesTest.TellingStorage, test: self(), agent: agent}
      %{client: client, fake: fake} = logged_in(storage: storage)
      engine = engine(client)
      :ok = Telixir.subscribe(client)
      :ok = await_idle(engine)

      _id = FakeTelegram.incoming(fake, 7, "one")
      assert_receive {:telixir_update, _client, _update, _entities}
      flush_saves()

      send(engine, :save)
      assert_receive {:saved, :save_progress, %{pts: pts}}
      refute_receive {:saved, _how, _updates}

      # Nothing new since: neither the timer nor stopping writes again.
      send(engine, :save)
      refute_receive {:saved, _how, _updates}

      _id = FakeTelegram.incoming(fake, 7, "two")
      assert_receive {:telixir_update, _client, _update, _entities}
      :ok = stop_supervised(client)
      assert_received {:saved, :save, %{pts: later}}
      assert later > pts
    end
  end

  describe "updates that come during the first login" do
    test "are delivered when updates.getState already counts them, without a difference" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")

      for text <- ["one", "two"], do: FakeTelegram.incoming(fake, 7, text)
      release.()

      assert texts(2) == ["one", "two"]
      assert_settled(client, fake, 0)
    end

    test "are delivered when updates.getState doesn't count them yet, in order" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")

      for pts <- [2, 1], do: push(fake, pts)
      release.()

      assert texts(2) == ["m1", "m2"]
      assert_settled(client, fake, 0)
    end

    test "are delivered when they come before the client knows it's logged in" do
      %{client: client, fake: fake, release: release} = login_held(:"auth.signIn")

      # Not the account's: nobody gets it after the login.
      token = %{_: :updateShort, update: %{_: :updateLoginToken}, date: 0}
      FakeTelegram.push_updates(fake, token)
      _id = FakeTelegram.incoming(fake, 7, "one")
      release.()

      assert texts(1) == ["one"]
      assert_settled(client, fake, 0)
    end

    test "are delivered when the answer to updates.getState overtakes them" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")
      {:ok, pid, _entry} = Lookup.lookup(client)

      :ok = :sys.suspend(pid)
      _id = FakeTelegram.incoming(fake, 7, "one")
      release.()
      # Time for the answer to reach the engine, if it doesn't wait for the client.
      Process.sleep(200)
      :ok = :sys.resume(pid)

      assert texts(1) == ["one"]
      assert_settled(client, fake, 0)
    end

    test "one that got lost on the way is fetched at once, and nothing comes twice" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")

      _id = FakeTelegram.incoming(fake, 7, "one")
      # Counted by the server, never pushed.
      2 = FakeTelegram.next_pts(fake.state)
      missed = message(2, "two")
      FakeTelegram.script_difference(fake, [difference([missed], 2)])
      release.()

      assert texts(2) == ["one", "two"]
      assert_settled(client, fake, 1)
    end

    test "a short message from someone unknown is fetched with its user" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")

      1 = FakeTelegram.next_pts(fake.state)
      fields = [id: 1, user_id: 7, message: "one", pts: 1, pts_count: 1, date: 0]
      short = Defaults.object(:updateShortMessage, fields)
      FakeTelegram.push_updates(fake, short)
      missed = message(1, "one")
      FakeTelegram.script_difference(fake, [difference([missed], 1)])
      release.()

      assert texts(1) == ["one"]
      assert_settled(client, fake, 1)
    end

    test "are still delivered when updates.getState fails first" do
      %{client: client, fake: fake, release: release} = login_held(:"auth.signIn")
      FakeTelegram.fail(fake.state, :"updates.getState", [{400, "FAILED"}])

      _id = FakeTelegram.incoming(fake, 7, "one")
      release.()
      engine = engine(client)
      :ok = await_failure(engine)
      assert %{sync: nil} = :sys.get_state(engine)
      send(engine, :retry_fetches)

      assert texts(1) == ["one"]
      assert_settled(client, fake, 0)
    end

    test "are forgotten when the account logs out before the answer" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")

      _id = FakeTelegram.incoming(fake, 7, "one")
      assert Telixir.log_out(client) == :ok
      release.()

      engine = engine(client)
      assert %{sync: nil, early: early, held: held} = :sys.get_state(engine)
      assert early == %{}
      assert Held.pop(held) == :empty
      refute_received {:telixir_update, _client, _update, _entities}
    end

    test "a login with nothing new asks for no difference" do
      %{client: client, fake: fake, release: release} = login_held(:"updates.getState")
      release.()
      assert_settled(client, fake, 0)
    end
  end

  # A client logging in, subscribed, with the answer to `method` held until `release.()`.
  defp login_held(method) do
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
    client = start_client(fake)
    :ok = Telixir.subscribe(client)
    ref = make_ref()
    FakeTelegram.fail(fake.state, method, [{:hold, self(), ref}])
    login = Task.async(fn -> Telixir.login(client, phone: @phone, code: @code) end)
    assert_receive {:held, ^ref, server}, 5_000

    release = fn ->
      send(server, {:release, ref})
      assert {:ok, _user} = Task.await(login)
    end

    %{client: client, fake: fake, release: release}
  end

  # The next `count` messages, in the order they came.
  defp texts(count) do
    for _n <- 1..count do
      assert_receive {:telixir_update, _client, %{_: :updateNewMessage, message: message}, _e},
                     2_000

      message.message
    end
  end

  # Nothing more is delivered, and `updates.getDifference` was asked `differences` times. The
  # wait is longer than the engine's for a gap (500 ms).
  defp assert_settled(client, fake, differences) do
    :ok = Updates.await_synced(client, 2_000)
    refute_receive {:telixir_update, _client, _update, _entities}, 700
    assert count_calls(fake, :"updates.getDifference") == differences
    assert count_calls(fake, :"updates.getState") >= 1
  end

  defp await_failure(engine, attempts \\ 200) do
    cond do
      :sys.get_state(engine).fetcher.failures > 0 -> :ok
      attempts == 0 -> flunk("updates.getState didn't fail")
      true -> Process.sleep(10) && await_failure(engine, attempts - 1)
    end
  end

  # Pushed without moving the state the server gives.
  defp push(fake, pts) do
    update = %{_: :updateNewMessage, message: message(pts, "m#{pts}"), pts: pts, pts_count: 1}
    container = %{_: :updates, updates: [update], users: [], chats: [], date: 0, seq: 0}
    FakeTelegram.push_updates(fake, container)
  end

  defp message(id, text) do
    peer = %{_: :peerUser, user_id: 7}
    Defaults.object(:message, id: id, peer_id: peer, message: text, date: 1)
  end

  defp difference(messages, pts) do
    %{
      _: :"updates.difference",
      new_messages: messages,
      new_encrypted_messages: [],
      other_updates: [],
      chats: [],
      users: [Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana")],
      state: %{_: :"updates.state", pts: pts, qts: 0, date: 1, seq: 0, unread_count: 0}
    }
  end

  defp flush_saves do
    receive do
      {:saved, _how, _updates} -> flush_saves()
    after
      0 -> :ok
    end
  end

  defp engine(client) do
    [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, client})
    engine
  end

  # Until the start's difference is done, so no fetch is running.
  defp await_idle(engine, attempts \\ 200) do
    state = :sys.get_state(engine)

    cond do
      state.sync != nil and not Fetcher.busy?(state.fetcher) -> :ok
      attempts == 0 -> flunk("the updates engine stayed busy")
      true -> Process.sleep(10) && await_idle(engine, attempts - 1)
    end
  end

  defp logged_in(extra \\ []) do
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
    client = start_client(fake, extra)
    {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
    :ok = Updates.await_synced(client, 2_000)
    %{client: client, fake: fake}
  end

  defp count_calls(fake, method) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == method))
  end

  defp start_client(fake, extra \\ []) do
    name = {:updates_engine_test, make_ref()}

    base = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    opts = Keyword.merge(base, extra)

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    name
  end
end
