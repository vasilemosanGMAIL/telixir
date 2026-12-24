defmodule Telixir.ClientTest.FailingStorage do
  # Defined before the tests: they run (async) as soon as their module is, before the rest
  # of this file compiles.
  @moduledoc false
  @behaviour Telixir.Storage

  @impl Telixir.Storage
  def init(opts), do: {:ok, Keyword.get(opts, :reason, :enospc)}

  @impl Telixir.Storage
  def load(_reason), do: {:ok, nil}

  @impl Telixir.Storage
  def save(reason, _data), do: {:error, reason}
end

defmodule Telixir.ClientTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Config
  alias Telixir.Client.Connection
  alias Telixir.Client.DC
  alias Telixir.Client.Lookup
  alias Telixir.Client.Sealed
  alias Telixir.MTProto.FakeProxy
  alias Telixir.MTProto.FakeServer
  alias Telixir.Storage.Data
  alias Telixir.Storage.Memory
  alias Telixir.TL.Defaults

  doctest Telixir.Error
  doctest Telixir.User
  doctest Telixir.Client.DC
  doctest Telixir.Telemetry
  doctest Telixir.Client.Telemetry

  @phone "+99966 2 1234"
  @code "22222"

  describe "Telixir.invoke/3" do
    test "sleeps through short FLOOD_WAITs and returns long ones" do
      %{client: client, fake: fake} = setup_client(flood_sleep_threshold: 0)
      FakeTelegram.fail(fake.state, :"help.getNearestDc", [{420, "FLOOD_WAIT_0"}])
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})

      FakeTelegram.fail(fake.state, :"help.getNearestDc", [{420, "FLOOD_WAIT_30"}])

      assert {:error, %Telixir.Error{type: :flood_wait, value: 30, code: 420}} =
               Telixir.invoke(client, %{_: :"help.getNearestDc"})
    end

    test "sends initConnection again after CONNECTION_NOT_INITED" do
      %{client: client, fake: fake} = setup_client()
      {:ok, _config} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      FakeTelegram.fail(fake.state, :"help.getNearestDc", [{400, "CONNECTION_NOT_INITED"}])
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      calls = FakeTelegram.calls(fake.state)
      assert Enum.count(calls, &(&1 == :"help.getConfig")) == 2
    end

    test "gives up after the retries" do
      %{client: client, fake: fake} = setup_client(flood_sleep_threshold: 0)
      errors = List.duplicate({420, "FLOOD_WAIT_0"}, 3)
      FakeTelegram.fail(fake.state, :"help.getNearestDc", errors)

      assert {:error, %Telixir.Error{type: :flood_wait}} =
               Telixir.invoke(client, %{_: :"help.getNearestDc"})
    end

    test "times out, and invoke!/3 raises" do
      %{client: client} = setup_client()
      request = %{_: :"help.getAppConfig", hash: 0}

      assert {:error, %Telixir.Error{type: :timeout}} =
               Telixir.invoke(client, request, timeout: 300)

      assert_raise Telixir.Error, ~r/no answer/, fn ->
        Telixir.invoke!(client, request, timeout: 300)
      end

      assert %{_: :nearestDc} = Telixir.invoke!(client, %{_: :"help.getNearestDc"})
    end

    test "waiting callers expire, release capacity, and dead callers are removed" do
      %{client: client} = setup_client(max_pending: 1)
      assert {:ok, _result} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      {:ok, pid, _entry} = Lookup.lookup(client)
      :sys.replace_state(pid, &Connection.unpublish/1)
      caller = spawn(fn -> Client.session(client, :infinity) end)
      await_waiting(pid, 1)

      assert {:error, %Telixir.Error{type: :overloaded}} =
               Client.session(client, 100)

      Process.exit(caller, :kill)
      assert %{waiting: empty} = await_waiting(pid, 0)
      assert empty == %{}
      assert {:error, %Telixir.Error{type: :timeout}} = Client.session(client, 10)
      assert %{waiting: expired} = await_waiting(pid, 0)
      assert expired == %{}
    end

    test "a dropped connection is a telemetry event, with no detail off the wire" do
      %{client: client} = setup_client()
      :ok = TelemetryCapture.attach(client)
      assert {:ok, _result} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      {:ok, pid, %{session: session}} = Lookup.lookup(client)

      for reason <- [{:socket, :closed}, {:transport, -404}, {:decode, <<1, 2, 3>>}, {1, 2}] do
        send(pid, {:telixir_mtproto, session, {:disconnected, reason}})
      end

      # A session the client doesn't know (one that already stopped): no DC to name.
      send(pid, {:telixir_mtproto, self(), {:disconnected, :handshake_timeout}})

      for reason <- [{:socket, :closed}, {:transport, -404}, :decode, :other] do
        assert_receive {:telemetry, [:telixir, :connection, :down], %{system_time: _time},
                        %{client: ^client, dc: 2, reason: ^reason}},
                       1_000
      end

      assert_receive {:telemetry, [:telixir, :connection, :down], _measurements,
                      %{dc: nil, reason: :handshake_timeout}},
                     1_000
    end

    test "unknown clients" do
      assert {:error, %Telixir.Error{type: :not_started}} =
               Telixir.invoke(:nobody, %{_: :"help.getConfig"})

      refute Telixir.authorized?(:nobody)
    end
  end

  describe "proxies" do
    test "an account logs in and calls through a SOCKS5 proxy, host given as a string" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      socks = FakeProxy.socks5({{127, 0, 0, 1}, fake.port})
      client = start_client(fake, proxy: {:socks5, "127.0.0.1", socks})

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      assert_received {:fake_socks5, %{target: {{127, 0, 0, 1}, port}}}
      assert port == fake.port
    end

    test "through an MTProxy with a dd secret, written as in its link" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      secret = :crypto.strong_rand_bytes(16)
      mtproxy = FakeProxy.obfuscated({{127, 0, 0, 1}, fake.port}, secret: secret)
      link_secret = "dd" <> Base.encode16(secret, case: :lower)
      client = start_client(fake, proxy: {:mtproxy, "127.0.0.1", mtproxy, link_secret})

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      assert_received {:fake_obfuscated, %{tag: <<0xDD, 0xDD, 0xDD, 0xDD>>, dc: 10_002}}
    end

    test "through a fake-TLS MTProxy, its ee secret in hex or base64 as links have it" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      secret = :crypto.strong_rand_bytes(16)
      mtproxy = FakeProxy.obfuscated({{127, 0, 0, 1}, fake.port}, secret: secret)
      opts = [secret: secret, domain: "cdn.example.org"]
      front = FakeProxy.fake_tls({{127, 0, 0, 1}, mtproxy}, opts)
      raw = <<0xEE, secret::binary, "cdn.example.org">>

      for link_secret <- [
            Base.encode16(raw, case: :lower),
            Base.url_encode64(raw, padding: false)
          ] do
        client = start_client(fake, proxy: {:mtproxy, "127.0.0.1", front, link_secret})

        assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
        assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
        assert_received {:fake_tls, %{domain?: true}}
        assert_received {:fake_obfuscated, %{tag: <<0xDD, 0xDD, 0xDD, 0xDD>>, dc: 10_002}}
        :ok = stop_supervised(client)
      end
    end

    test "the sessions prefetch future salts a keepalive after connecting, and use them" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake, keepalive: 1_000)
      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)

      assert_receive {:fake_dc_salts, _request}, 3_000
      Process.sleep(100)

      # The fake DC's first salt is 100 (Telixir.MTProto.FakeDC): the next request carries it.
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc, %{salt: <<100::little-64>>}}
    end

    test "the home session learns the DC's other addresses from help.getConfig" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake, [])

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      # The fake lists the home DC at port 443 besides the port the client connected to.
      {:ok, _pid, %{session: session}} = Lookup.lookup(client)
      {_state, data} = :sys.get_state(session)
      assert data.fallbacks == [{{127, 0, 0, 1}, 443}]
    end

    test "bad proxies raise without showing the secret; inspect hides it" do
      ok = Config.new!(name: :x, api_id: 1, api_hash: "h", obfuscated: true)
      assert ok.obfuscated

      secret = "dd" <> String.duplicate("ab", 16)

      config =
        Config.new!(
          name: :x,
          api_id: 1,
          api_hash: "h",
          proxy: {:mtproxy, "p", 443, secret}
        )

      assert {:mtproxy, ~c"p", 443, <<0xDD, _rest::binary-16>>} = config.proxy
      # Decoded, the secret's bytes would show as numbers.
      shown = inspect(config, limit: :infinity)
      refute shown =~ "171, 171"
      refute shown =~ "mtproxy"

      # An ee secret in every form a link or a program may give it.
      raw = <<0xEE, 0xFB::128, "example.com">>

      for given <- [
            raw,
            Base.encode16(raw),
            Base.encode64(raw),
            Base.url_encode64(raw, padding: false)
          ] do
        proxy = {:mtproxy, "p", 443, given}
        config = Config.new!(name: :x, api_id: 1, api_hash: "h", proxy: proxy)
        assert config.proxy == {:mtproxy, ~c"p", 443, raw}
      end

      for {proxy, message} <- [
            {{:mtproxy, "p", 443, "ee" <> String.duplicate("ab", 16)}, ~r/and a domain/},
            {{:mtproxy, "p", 443, "ee" <> String.duplicate("ab", 16) <> "2020"},
             ~r/and a domain/},
            {{:mtproxy, "p", 443, String.duplicate("zz", 16)}, ~r/MTProxy secret is/},
            {{:mtproxy, "p", 443, String.duplicate("ab!", 11)}, ~r/isn't hex or base64/},
            {{:socks5, "p", 1080, username: "ana"}, ~r/together/},
            {{:http, "p", 80}, ~r/expected \{:socks5/}
          ] do
        error =
          assert_raise ArgumentError, message, fn ->
            Config.new!(name: :x, api_id: 1, api_hash: "h", proxy: proxy)
          end

        refute error.message =~ "abab"
      end

      assert_raise ArgumentError, ~r/:obfuscated/, fn ->
        Config.new!(name: :x, api_id: 1, api_hash: "h", obfuscated: "yes")
      end
    end

    test ":keepalive: 1 to 70 s, in ms" do
      for ok <- [1_000, 70_000] do
        assert %{keepalive: ^ok} =
                 Config.new!(name: :x, api_id: 1, api_hash: "h", keepalive: ok)
      end

      assert %{keepalive: 60_000} = Config.new!(name: :x, api_id: 1, api_hash: "h")

      for bad <- [999, 70_001, 1.5e3, "60s"] do
        assert_raise ArgumentError, ~r/:keepalive: expected an integer from 1000 to 70000/, fn ->
          Config.new!(name: :x, api_id: 1, api_hash: "h", keepalive: bad)
        end
      end
    end
  end

  describe "DC migration" do
    test "PHONE_MIGRATE moves the client to the other DC and logs in there" do
      home = FakeTelegram.start(dc: 4, accounts: %{@phone => %{id: 42, password: nil}})
      first = FakeTelegram.start(other_dcs: [{4, home.port}], migrate: %{@phone => 4})
      agent = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      client = start_client(first, storage: {Telixir.Storage.Memory, agent: agent})

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      assert %Data{dc: 4, user_id: 42, auth_keys: keys} = Agent.get(agent, & &1.data)
      assert Map.keys(keys) == [2, 4]
    end

    test "FILE_MIGRATE and STATS_MIGRATE go back to the caller: the account stays home" do
      %{client: client, fake: fake} = setup_client([])

      for {name, type} <- [{"FILE_MIGRATE_4", :file_migrate}, {"STATS_MIGRATE_4", :stats_migrate}] do
        FakeTelegram.fail(fake.state, :"help.getNearestDc", [{303, name}])

        assert {:error, %Telixir.Error{type: ^type, code: 303, value: 4}} =
                 Telixir.invoke(client, %{_: :"help.getNearestDc"})
      end

      {:ok, pid, _entry} = Lookup.lookup(client)
      assert :sys.get_state(pid).data.dc == 2
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
    end
  end

  # A -404 transport error isn't authenticated: it must never cost a login.
  describe "an auth key the server says it doesn't know" do
    test "with no account logged in, it's replaced by a new one" do
      fake = FakeTelegram.start()
      client = start_client(fake, [])
      {:ok, %{session: session}} = Client.session(client, 5_000)
      {:ok, pid, _entry} = Lookup.lookup(client)
      old = :sys.get_state(pid).data.auth_keys[2]

      send(pid, {:telixir_mtproto, session, {:auth_key_unknown, old.auth_key.id, 1}})
      assert await_new_key(pid, old) != old
    end

    test "with an account logged in, it's kept and the client goes on" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake, [])
      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      {:ok, pid, %{session: session}} = Lookup.lookup(client)
      old = :sys.get_state(pid).data.auth_keys[2]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # Once per run of -404s.
          for streak <- 1..3,
              do:
                send(
                  pid,
                  {:telixir_mtproto, session, {:auth_key_unknown, old.auth_key.id, streak}}
                )

          :sys.get_state(pid)
        end)

      assert [_once] = Regex.scan(~r/doesn't know the account's auth key; keeping it/, log)
      refute log =~ "99966"
      assert :sys.get_state(pid).data.auth_keys[2] == old
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(client)
    end
  end

  describe "Telixir.Storage.File" do
    @tag :tmp_dir
    test "round-trips encrypted data", %{tmp_dir: dir} do
      key = :crypto.strong_rand_bytes(32)
      {:ok, storage} = Telixir.Storage.File.init(path: Path.join(dir, "a.session"), key: key)
      assert Telixir.Storage.File.load(storage) == {:ok, nil}

      data = %Data{dc: 2, user_id: 7, auth_keys: %{2 => %{secret: "auth key bytes"}}}
      assert Telixir.Storage.File.save(storage, data) == :ok
      assert Telixir.Storage.File.load(storage) == {:ok, data}
      path = Path.join(dir, "a.session")
      contents = File.read!(path)
      refute contents =~ "auth key bytes"
    end

    @tag :tmp_dir
    test "a wrong key or changed bytes fail to load", %{tmp_dir: dir} do
      path = Path.join(dir, "b.session")
      {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))
      :ok = Telixir.Storage.File.save(storage, %Data{dc: 2})

      {:ok, other} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))
      assert Telixir.Storage.File.load(other) == {:error, :decrypt_failed}

      <<head::binary-40, byte, rest::binary>> = File.read!(path)
      File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>)
      assert Telixir.Storage.File.load(storage) == {:error, :decrypt_failed}

      File.write!(path, "not a session")
      assert Telixir.Storage.File.load(storage) == {:error, :decrypt_failed}
    end

    @tag :tmp_dir
    test "data it can't decode is an error, never an exception showing the bytes", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "c.session")
      key = :crypto.strong_rand_bytes(32)
      {:ok, storage} = Telixir.Storage.File.init(path: path, key: key)

      # Authenticated, but holding an atom no module has (written by hand, so this test
      # doesn't create it): :safe refuses it even after the library's modules are loaded.
      random = :crypto.strong_rand_bytes(8)
      name = "telixir_never_seen_" <> Base.encode16(random)
      plain = <<131, 119, byte_size(name), name::binary>>
      iv = :crypto.strong_rand_bytes(12)
      aad = "tg-storage-v1"
      {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plain, aad, true)
      File.write!(path, ["TGS1", iv, tag, cipher])

      assert Telixir.Storage.File.load(storage) == {:error, :invalid_data}
    end

    test "needs a path and a 32-byte key" do
      assert {:error, _missing} = Telixir.Storage.File.init(path: "x")
      assert {:error, _short} = Telixir.Storage.File.init(path: "x", key: "short")
      {:ok, storage} = Telixir.Storage.File.init(path: "missing/dir/x.session", key: <<0::256>>)
      assert {:error, _reason} = Telixir.Storage.File.save(storage, %Data{})
    end

    test "a failed save is logged without its data, and the client goes on" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          client = start_client(fake, storage: {Telixir.ClientTest.FailingStorage, []})
          assert {:ok, %Telixir.User{}} = Telixir.login(client, phone: @phone, code: @code)
          assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, %{_: :"help.getNearestDc"})
          # Stopped here, so its last save's warning is captured too.
          :ok = stop_supervised(client)
        end)

      assert log =~ "saving the session failed (:enospc)"
      refute log =~ @phone
    end

    test "a failed save's reason is shown only as an atom or a struct's name" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      # Unique: capture_log also gets other async tests' logs, and some log "secret" on purpose.
      secret = "unshown-#{System.unique_integer([:positive])}"

      for {reason, shown} <- [
            {%File.Error{reason: :eacces, path: secret}, "(File.Error)"},
            {{:write, secret}, "(an error)"}
          ] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            client =
              start_client(fake, storage: {Telixir.ClientTest.FailingStorage, reason: reason})

            assert {:ok, %Telixir.User{}} = Telixir.login(client, phone: @phone, code: @code)
            :ok = stop_supervised(client)
          end)

        assert log =~ "saving the session failed " <> shown
        refute log =~ secret
      end
    end

    @tag :tmp_dir
    test "a directory where the file should be is an error", %{tmp_dir: dir} do
      {:ok, storage} = Telixir.Storage.File.init(path: dir, key: <<0::256>>)
      assert {:error, _reason} = Telixir.Storage.File.load(storage)
    end

    @tag :tmp_dir
    test "a client starts from a file storage", %{tmp_dir: dir} do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      storage = {Telixir.Storage.File, path: Path.join(dir, "c.session"), key: <<1::256>>}
      client = start_client(fake, storage: storage)
      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
    end

    test "a session exported as a string starts another client logged in" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      key = :crypto.strong_rand_bytes(32)
      first = start_client(fake, [])

      assert {:error, %Telixir.Error{type: :unauthorized}} =
               Telixir.Session.export(first, key: key)

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(first, phone: @phone, code: @code)
      assert {:ok, session} = Telixir.Session.export(first, key: key)
      assert session =~ ~r/^[A-Za-z0-9_-]+$/
      assert {:ok, %Telixir.Storage.Data{user_id: 42}} = Telixir.Session.parse(session, key: key)

      second = start_client(fake, storage: {Telixir.Storage.String, session: session, key: key})
      assert Telixir.authorized?(second)
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(second)

      other_key = :crypto.strong_rand_bytes(32)

      assert {:error, %Telixir.Error{type: :decrypt_failed}} =
               Telixir.Session.parse(session, key: other_key)

      assert {:error, %Telixir.Error{type: :decrypt_failed}} =
               Telixir.Session.parse("not base64!", key: key)

      cut = String.slice(session, 0..-3//1)

      assert {:error, %Telixir.Error{type: :decrypt_failed}} =
               Telixir.Session.parse(cut, key: key)

      assert %Telixir.Storage.Data{user_id: 42} = Telixir.Session.parse!(session, key: key)
      assert Telixir.Session.export!(first, key: key) =~ ~r/^[A-Za-z0-9_-]+$/

      error = assert_raise Telixir.Error, fn -> Telixir.Session.parse!(cut, key: key) end
      assert error.type == :decrypt_failed

      assert_raise ArgumentError, ~r/needs :key, 32 bytes/, fn ->
        Telixir.Session.export(first, key: "short")
      end

      assert Telixir.Storage.String.init(session: session) ==
               {:error, :session_and_32_byte_key_required}

      Process.flag(:trap_exit, true)
      bad = [storage: {Telixir.Storage.String, session: session, key: other_key}]
      opts = [name: :bad_session, api_id: 1, api_hash: "h"] ++ bad
      assert {:error, {:storage, :decrypt_failed}} = Telixir.start_link(opts)
    end

    test "a String-storage client hides the session and key" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      key = :crypto.strong_rand_bytes(32)
      first = start_client(fake, [])
      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(first, phone: @phone, code: @code)
      {:ok, session} = Telixir.Session.export(first, key: key)

      storage = {Telixir.Storage.String, session: session, key: key}
      opts = [name: :string_spec, api_id: 1, api_hash: "h", storage: storage]
      spec = inspect(Telixir.child_spec(opts), limit: :infinity)
      refute spec =~ session
      refute spec =~ inspect(key)

      second = start_client(fake, storage: storage)
      assert Telixir.authorized?(second)
      {:ok, pid, _entry} = Lookup.lookup(second)
      state = inspect(:sys.get_state(pid), limit: :infinity)
      refute state =~ session
      refute state =~ inspect(key)

      short = binary_part(key, 0, 31)
      error = assert_raise ArgumentError, fn -> Telixir.Session.export(first, key: short) end
      refute error.message =~ inspect(short)
      refute error.message =~ short
    end

    test "a session string: other sealed data, a changed character, a trailing newline" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      key = :crypto.strong_rand_bytes(32)
      client = start_client(fake, [])
      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: @code)
      {:ok, session} = Telixir.Session.export(client, key: key)

      sealed = Sealed.seal(%{not: :data}, key, "tg-session-v1")
      binary = IO.iodata_to_binary(sealed)
      other = Base.url_encode64(binary, padding: false)

      assert {:error, %Telixir.Error{type: :invalid_data}} =
               Telixir.Session.parse(other, key: key)

      middle = div(String.length(session), 2)
      old = String.at(session, middle)
      new = if old == "A", do: "B", else: "A"
      {head, tail} = String.split_at(session, middle)
      changed = head <> new <> String.slice(tail, 1..-1//1)

      assert {:error, %Telixir.Error{type: :decrypt_failed}} =
               Telixir.Session.parse(changed, key: key)

      assert {:ok, %Data{user_id: 42}} = Telixir.Session.parse(session <> "\n", key: key)
    end

    test "the pid start_link/1 returns finds the client; a second one by that name fails" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      name = start_client(fake, [])
      [{account, _value}] = Registry.lookup(Telixir.Client.Registry, {:telixir_account, name})

      assert {:ok, %Telixir.User{id: 42}} = Telixir.login(account, phone: @phone, code: @code)
      assert Telixir.authorized?(account)

      opts = [name: name, api_id: 1, api_hash: "h"]
      Process.flag(:trap_exit, true)
      assert {:error, {:already_started, client}} = Telixir.start_link(opts)
      assert [{^client, _entry}] = Registry.lookup(Telixir.Client.Registry, name)
    end

    test "options: unknown, missing and bad ones are clear errors that never show a value" do
      base = [name: :options, api_id: 1, api_hash: "secret-hash"]

      typo = [flood_sleep_treshold: 5] ++ base
      unknown = assert_raise ArgumentError, fn -> Telixir.start_link(typo) end
      assert unknown.message =~ "unknown option :flood_sleep_treshold"
      assert unknown.message =~ "did you mean :flood_sleep_threshold?"

      bare = Keyword.put(base, :storage, Telixir.Storage.File)
      storage = assert_raise ArgumentError, fn -> Telixir.start_link(bare) end
      assert storage.message =~ "invalid :storage: expected {module, keyword}"

      missing =
        assert_raise ArgumentError, fn -> Telixir.start_link(name: :options, api_id: 1) end

      assert missing.message =~ "missing option :api_hash"

      bad_id = Keyword.put(base, :api_id, "1")
      hidden = assert_raise ArgumentError, fn -> Telixir.child_spec(bad_id) end
      refute hidden.message =~ "secret-hash"
    end

    test "a flood wait longer than the call's time left comes back at once" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      client = start_client(fake, [])
      # Not help.getConfig: the client's own initConnection sends that one.
      FakeTelegram.fail(fake.state, :"help.getNearestDc", [{420, "FLOOD_WAIT_5"}])

      {elapsed, result} =
        :timer.tc(fn -> Telixir.invoke(client, %{_: :"help.getNearestDc"}, timeout: 2_000) end)

      assert {:error, %Telixir.Error{type: :flood_wait, value: 5}} = result
      assert elapsed < 1_500_000
    end

    test "a storage that fails stops the client" do
      bad = {Telixir.Storage.File, path: "x"}
      opts = [name: :bad_storage, api_id: 1, api_hash: "h", storage: bad]
      Process.flag(:trap_exit, true)
      assert {:error, {:storage, :path_and_32_byte_key_required}} = Telixir.start_link(opts)
    end
  end

  describe "Telixir.Client.DC" do
    test "finds non-media, non-CDN addresses in a config, IPv4 ones first" do
      options = [
        Defaults.object(:dcOption, id: 4, ip_address: "::1", ipv6: true, port: 1),
        Defaults.object(:dcOption,
          id: 4,
          ip_address: "10.0.0.1",
          media_only: true,
          port: 2
        ),
        Defaults.object(:dcOption, id: 4, ip_address: "not an ip", port: 3),
        Defaults.object(:dcOption, id: 4, ip_address: "10.0.0.3", port: 70_000),
        Defaults.object(:dcOption, id: 4, ip_address: "10.0.0.4", port: 443)
      ]

      config = Defaults.object(:config, dc_options: options)

      assert DC.addresses(config, 4, false) == [
               {{10, 0, 0, 4}, 443},
               {{0, 0, 0, 0, 0, 0, 0, 1}, 1}
             ]

      assert DC.addresses(config, 5, false) == []
      assert DC.addresses(nil, 4, false) == []
      assert DC.bootstrap(false) == {2, {149, 154, 167, 50}, 443}
    end
  end

  describe "errors and secrets" do
    test "MTProto errors map to Telixir errors" do
      closed = Telixir.MTProto.Error.new({:socket, :closed})
      assert %Telixir.Error{type: :network} = Telixir.Error.from_mtproto(closed)
      failed = Telixir.MTProto.Error.new(:dh_gen_fail)
      assert %Telixir.Error{type: :protocol} = Telixir.Error.from_mtproto(failed)

      unregistered = Telixir.Error.from_rpc(401, "AUTH_KEY_UNREGISTERED")
      password_needed = Telixir.Error.from_rpc(401, "SESSION_PASSWORD_NEEDED")
      assert Telixir.Error.logged_out?(unregistered)
      refute Telixir.Error.logged_out?(password_needed)
      invalid = Telixir.Error.from_rpc(400, "PHONE_CODE_INVALID")
      assert Exception.message(invalid) == "the login code is wrong (PHONE_CODE_INVALID)"
    end

    test "inspect never shows the API hash, auth keys or phone numbers" do
      config = Config.new!(name: :x, api_id: 1, api_hash: "very-secret-hash")
      refute inspect(config) =~ "very-secret-hash"
      refute inspect(%Data{auth_keys: %{2 => "key bytes"}}) =~ "key bytes"
      raw = Defaults.object(:user, id: 1, phone: "99966")
      user = Telixir.User.from_tl(raw)
      refute inspect(user) =~ "99966"
    end

    test "bad options raise" do
      assert_raise ArgumentError, fn ->
        Config.new!(name: :x, api_id: "1", api_hash: "h")
      end

      assert_raise ArgumentError, fn -> Config.new!(name: :x) end
    end

    test "initConnection sends the app language and the full system locale separately" do
      default = Config.new!(name: :x, api_id: 1, api_hash: "h")
      assert %{query: %{lang_code: "en", system_lang_code: "en-US"}} = wrapped(default)

      custom =
        Config.new!(name: :x, api_id: 1, api_hash: "h", system_lang_code: "ro-MD")

      assert %{query: %{lang_code: "en", system_lang_code: "ro-MD"}} = wrapped(custom)
    end

    test "child_spec/1 is keyed by name" do
      assert %{id: {Telixir, :agent}} = Telixir.child_spec(name: :agent, api_id: 1, api_hash: "h")
    end

    # Supervisor reports print the start call, and crash reports print the process state.
    @tag :tmp_dir
    test "child specs and a client's state never show the API hash or storage key", %{
      tmp_dir: dir
    } do
      key = :crypto.strong_rand_bytes(32)
      storage = {Telixir.Storage.File, path: Path.join(dir, "s.session"), key: key}
      opts = [name: :secret_spec, api_id: 1, api_hash: "very-secret-hash", storage: storage]
      spec = inspect(Telixir.child_spec(opts), limit: :infinity)
      refute spec =~ "very-secret-hash"
      refute spec =~ inspect(key)

      fake = FakeTelegram.start()
      client = start_client(fake, api_hash: "very-secret-hash", storage: storage)
      {:ok, pid, _entry} = Lookup.lookup(client)
      state = inspect(:sys.get_state(pid), limit: :infinity)
      refute state =~ "very-secret-hash"
      refute state =~ inspect(key)
      assert state =~ "Telixir.Storage.File"
    end
  end

  defp wrapped(config), do: Config.wrap(config, %{_: :"help.getConfig"})

  defp await_new_key(pid, old, attempts \\ 200) do
    key = :sys.get_state(pid).data.auth_keys[2]

    if key != old or attempts == 0 do
      key
    else
      Process.sleep(20)
      await_new_key(pid, old, attempts - 1)
    end
  end

  defp await_waiting(pid, count, attempts \\ 100) do
    state = :sys.get_state(pid)

    if map_size(state.waiting) == count or attempts == 0 do
      assert map_size(state.waiting) == count
      state
    else
      Process.sleep(5)
      await_waiting(pid, count, attempts - 1)
    end
  end

  defp setup_client(extra \\ []) do
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
    %{client: start_client(fake, extra), fake: fake}
  end

  defp start_client(fake, extra) do
    name = {:client_test, make_ref()}

    opts =
      Keyword.merge(
        [
          name: name,
          api_id: 1,
          api_hash: "test-hash",
          test: true,
          dc: {2, {127, 0, 0, 1}, fake.port},
          rsa_keys: [FakeServer.rsa().public]
        ],
        extra
      )

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    name
  end
end
