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

  alias Telixir.Client.Updates
  alias Telixir.Client.Updates.Fetcher
  alias Telixir.MTProto.FakeServer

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
