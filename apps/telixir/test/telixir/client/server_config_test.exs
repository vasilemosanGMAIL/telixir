defmodule Telixir.Client.ServerConfigTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Connection
  alias Telixir.Client.DC
  alias Telixir.Client.Lookup
  alias Telixir.Client.ServerConfig
  alias Telixir.Client.Updates
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Api
  alias Telixir.TL.Defaults

  doctest ServerConfig

  @phone "+99966"
  @v4 {10, 0, 0, 7}
  @v6 {0x2001, 0xDB8, 0, 0, 0, 0, 0, 7}
  @minute 60_000

  describe "addresses" do
    test "IPv6 ones come first when the config says force_try_ipv6" do
      options = [option(4, "10.0.0.7"), option(4, "2001:db8::7", ipv6: true)]
      config = Defaults.object(:config, dc_options: options)
      forced = %{config | flags: [:force_try_ipv6]}

      assert DC.addresses(config, 4, false) == [{@v4, 443}, {@v6, 443}]
      assert DC.addresses(forced, 4, false) == [{@v6, 443}, {@v4, 443}]

      # As the server sends it, not only as Defaults builds it.
      bytes =
        forced
        |> Api.encode()
        |> IO.iodata_to_binary()

      {:ok, decoded} = Api.decode(bytes)
      assert DC.addresses(decoded, 4, false) == [{@v6, 443}, {@v4, 443}]
    end

    test "a saved address is used while it's listed, and the home DC's always" do
      saved = %{2 => {{10, 0, 0, 2}, 443}, 4 => {{10, 0, 0, 4}, 443}}
      options = [option(2, "10.0.0.20"), option(4, "10.0.0.7"), option(4, "10.0.0.4")]
      state = connection(saved, options)

      assert Connection.address(state, 4) == {:ok, {4, {10, 0, 0, 4}, 443}}
      assert Connection.address(state, 2) == {:ok, {2, {10, 0, 0, 2}, 443}}
      assert Connection.addresses(state, 2) == [{{10, 0, 0, 20}, 443}, {{10, 0, 0, 2}, 443}]
      assert Connection.address(state, 5) == :error

      moved = connection(saved, [option(4, "10.0.0.7")])
      assert Connection.address(moved, 4) == {:ok, {4, @v4, 443}}
      unlisted = connection(saved, [])
      assert Connection.address(unlisted, 4) == {:ok, {4, {10, 0, 0, 4}, 443}}
    end

    test "force_try_ipv6 wins over a saved IPv4 address, which stays among the others" do
      options = [option(2, "10.0.0.7"), option(2, "2001:db8::7", ipv6: true)]
      plain = connection(%{2 => {@v4, 443}}, options)
      state = put_in(plain.tl_config.flags, [:force_try_ipv6])

      assert Connection.address(state, 2) == {:ok, {2, @v6, 443}}
      assert Connection.addresses(state, 2) == [{@v6, 443}, {@v4, 443}]
    end
  end

  describe "a running client" do
    test "uses the addresses of updateDcOptions at once, and asks for the config soon" do
      {fake, client} = logged_in()
      pid = pid(client)
      push(fake, %{_: :updateDcOptions, dc_options: [option(2, "10.0.0.7")]})

      # A real one is asked for a minute after the last at the earliest, at random up to 30 s.
      state = until(pid, &({@v4, 443} in fallbacks(&1)))
      assert_in_delta Process.read_timer(state.refresh.timer), @minute, 31_000
      assert asked(fake) == 1
    end

    test "updateConfig asks for the config again, once for many" do
      {fake, client} = logged_in()
      pid = pid(client)
      FakeTelegram.put_config(fake, dc_options: [option(2, "10.0.0.8")])
      before = :sys.get_state(pid).refresh.timer

      for _again <- 1..5, do: push(fake, %{_: :updateConfig})
      planned = until(pid, &(&1.refresh.timer != before))
      assert Process.read_timer(planned.refresh.timer) <= 91_000

      send(pid, :refresh_config)
      state = until(pid, &({{10, 0, 0, 8}, 443} in fallbacks(&1)))
      assert asked(fake) == 2
      assert state.refresh.failures == 0
    end

    test "a refresh that fails keeps the old addresses and waits longer each time" do
      {fake, client} = logged_in()
      pid = pid(client)
      before = :sys.get_state(pid)
      known = fallbacks(before)
      errors = [{500, "INTERNAL"}, {420, "FLOOD_WAIT_3000"}]
      FakeTelegram.fail(fake.state, :"help.getConfig", errors)

      send(pid, :refresh_config)
      failed = until(pid, &(&1.refresh.failures == 1))
      assert fallbacks(failed) == known
      assert_in_delta Process.read_timer(failed.refresh.timer), 90_000, 31_000

      send(pid, :refresh_config)
      limited = until(pid, &(&1.refresh.failures == 2))
      assert Process.read_timer(limited.refresh.timer) > 2_900_000

      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      send(pid, :refresh_config)
      state = until(pid, &(&1.refresh.failures == 0))
      assert Process.read_timer(state.refresh.timer) > 3_500_000
    end

    test "the config is asked for again after it expires, spread over 10 minutes" do
      {_fake, client} = logged_in(config: [date: 1_000, expires: 1_000 + 7_200])
      left = Process.read_timer(:sys.get_state(pid(client)).refresh.timer)
      assert left in 7_190_000..7_800_000
    end

    test "a session on another DC gets that DC's new addresses" do
      files = FakeTelegram.start(dc: 4)
      {fake, client} = logged_in(other_dcs: [{4, files.port}])
      {:ok, %{session: session}} = Client.dc_session(client, 4, 5_000)
      push(fake, %{_: :updateDcOptions, dc_options: [option(4, "10.0.0.7")]})

      _state = until(pid(client), &({@v4, 443} in listed(&1, 4)))
      {_name, data} = :sys.get_state(session)
      assert {@v4, 443} in data.fallbacks
    end
  end

  test "a change that arrives before the first config only plans a request" do
    state = %{connection(%{}, []) | tl_config: nil}

    assert %{tl_config: nil, refresh: %{due: due}} =
             ServerConfig.changed(state, [option(2, "1.1.1.1")])

    assert is_integer(due)
  end

  test "no request while initConnection is on its way" do
    ready = connection(%{}, [])
    state = Map.put(ready, :init, make_ref())
    assert %{refresh: %{task: nil, due: due}} = ServerConfig.ask(state)
    assert is_integer(due)
  end

  test "a session that stops under the request is a failed refresh" do
    dead = spawn(fn -> :ok end)
    ready = connection(%{}, [])
    state = Map.merge(ready, %{init: nil, session: dead})
    %{refresh: %{task: task}} = ServerConfig.ask(state)
    assert_receive {^task, {:error, _no_session}}, 5_000
  end

  defp connection(addresses, options) do
    %{
      data: %{dc: 2, addresses: addresses},
      config: %{obfuscated: false},
      tl_config: Defaults.object(:config, dc_options: options),
      refresh: %ServerConfig{}
    }
  end

  defp option(id, ip, fields \\ []),
    do: Defaults.object(:dcOption, [id: id, ip_address: ip, port: 443] ++ fields)

  defp logged_in(opts \\ []) do
    fake = FakeTelegram.start([accounts: %{@phone => %{id: 42, password: nil}}] ++ opts)
    client = {:server_config_test, make_ref()}

    opts = [
      name: client,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, opts}, id: client)
    assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: "22222")
    assert :ok = Updates.await_synced(client)
    {fake, client}
  end

  defp push(fake, update),
    do: FakeTelegram.push_updates(fake, %{_: :updateShort, update: update, date: 1})

  defp pid(client) do
    {:ok, pid, _entry} = Lookup.lookup(client)
    pid
  end

  defp asked(fake) do
    requests = FakeTelegram.requests(fake)
    Enum.count(requests, &match?({:"help.getConfig", _request}, &1))
  end

  defp fallbacks(state), do: listed(state, 2)
  defp listed(state, dc_id), do: DC.addresses(state.tl_config, dc_id, false)

  defp until(pid, done?, tries \\ 500) do
    state = :sys.get_state(pid)

    cond do
      done?.(state) -> state
      tries == 0 -> flunk("the client never got there")
      true -> Process.sleep(10) && until(pid, done?, tries - 1)
    end
  end
end
