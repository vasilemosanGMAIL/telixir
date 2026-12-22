defmodule Telixir.MTProto.TransportTest do
  # Obfuscation against Telethon's (test/fixtures/obfuscation_vectors.txt), then whole sessions
  # through the fake proxies of test/support/fake_proxy.exs, in front of a fake DC.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.FakeDC
  alias Telixir.MTProto.FakeProxy
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.Session
  alias Telixir.MTProto.Transport
  alias Telixir.MTProto.Transport.FakeTls
  alias Telixir.MTProto.Transport.Obfuscated
  alias Telixir.MTProto.Transport.Socks5
  alias Telixir.MTProto.Vectors

  doctest Telixir.MTProto.Transport
  doctest Telixir.MTProto.Transport.Obfuscated

  @nearest %{_: :nearestDc, country: "MD", this_dc: 2, nearest_dc: 2}
  @localhost {127, 0, 0, 1}

  describe "obfuscation, against Telethon" do
    test "the same header, and the same streams both ways" do
      vectors = Vectors.read("obfuscated", "obfuscation_vectors.txt")
      assert length(vectors) == 7

      for [
            init,
            tag,
            <<dc::little-signed-16>>,
            secret,
            header,
            payload,
            encrypted,
            server,
            decrypted
          ] <-
            vectors do
        assert Obfuscated.valid_init?(init)
        {sent, streams} = Obfuscated.start(init, tag, dc, mtproxy_secret(secret))
        assert sent == header

        # The stream goes on across calls: split each input in two.
        assert in_two(streams.encrypt, payload) == encrypted
        assert in_two(streams.decrypt, server) == decrypted
      end
    end

    test "a frame encrypted in batches decrypts to the whole frame" do
      tag = <<0xEE, 0xEE, 0xEE, 0xEE>>
      {header, _streams} = Obfuscated.start(tag, 2, nil)
      # An upload part's shape: two small binaries, then 16 KiB chunks and a short last one.
      chunks = for size <- [16_384, 16_384, 16_384, 100], do: :crypto.strong_rand_bytes(size)
      packet = [<<1::64>>, <<2::128>> | chunks]
      plain = IO.iodata_to_binary(packet)

      for codec <- [:intermediate, :padded] do
        # Two streams from one header: one encrypts in batches, the other (CTR) decrypts.
        {_sent, sending} = Obfuscated.start(header, tag, 2, nil)
        {_sent, reading} = Obfuscated.start(header, tag, 2, nil)
        transport = %Transport{codec: codec, encrypt: sending.encrypt}
        frame = Transport.frame(transport, packet)
        framed = IO.iodata_to_binary(frame)

        <<length::little-32, body::binary>> = :crypto.crypto_update(reading.encrypt, framed)
        assert byte_size(body) == length
        assert binary_part(body, 0, byte_size(plain)) == plain
        assert (length - byte_size(plain)) in if(codec == :padded, do: 0..3, else: [0])
      end
    end

    test "padded frames carry 0 to 3 bytes of the padding drawn once per VM" do
      tag = <<0xEE, 0xEE, 0xEE, 0xEE>>
      {header, _streams} = Obfuscated.start(tag, 2, nil)
      {_sent, sending} = Obfuscated.start(header, tag, 2, nil)
      {_sent, reading} = Obfuscated.start(header, tag, 2, nil)
      transport = %Transport{codec: :padded, encrypt: sending.encrypt}
      packet = <<1::64, 2::64>>

      lengths =
        for _round <- 1..200 do
          frame = Transport.frame(transport, packet)
          framed = IO.iodata_to_binary(frame)
          <<length::little-32, body::binary>> = :crypto.crypto_update(reading.encrypt, framed)
          <<^packet::binary-16, padding::binary>> = body
          cached = :persistent_term.get({Transport, :padding})
          assert padding == binary_part(cached, 0, byte_size(padding))
          length - 16
        end

      drawn = Enum.uniq(lengths)
      assert Enum.sort(drawn) == [0, 1, 2, 3]
    end

    test "random headers are valid, and carry the tag and DC" do
      for _round <- 1..200 do
        {header, _streams} = Obfuscated.start(<<0xDD, 0xDD, 0xDD, 0xDD>>, -4, nil)
        assert byte_size(header) == 64
        assert Obfuscated.valid_init?(header)
      end
    end
  end

  describe "options" do
    test "are checked, naming the option but never the secret" do
      secret = <<0xEE, 7::128>>

      error =
        assert_raise ArgumentError, fn ->
          Transport.validate!(proxy: {:mtproxy, @localhost, 443, secret})
        end

      refute error.message =~ inspect(secret)

      assert_raise ArgumentError, ~r/bad port/, fn ->
        Transport.validate!(proxy: {:socks5, @localhost, 0, []})
      end

      assert_raise ArgumentError, ~r/together/, fn ->
        Transport.validate!(proxy: {:socks5, @localhost, 1080, username: "ana"})
      end

      assert_raise ArgumentError, ~r/1-255 bytes/, fn ->
        Transport.validate!(proxy: {:socks5, @localhost, 1080, username: "", password: "x"})
      end

      assert_raise ArgumentError, ~r/expected \{:socks5/, fn ->
        Transport.validate!(proxy: {:http, @localhost, 8080})
      end

      assert_raise ArgumentError, ~r/:obfuscated/, fn -> Transport.validate!(obfuscated: :yes) end
      assert_raise ArgumentError, fn -> Session.start_link(host: @localhost, obfuscated: 1) end

      assert :ok = Transport.validate!(proxy: {:mtproxy, @localhost, 443, <<0xDD, 1::128>>})
      assert :ok = Transport.validate!(proxy: {:socks5, ~c"proxy", 1080, []})
    end

    test "a session's inspect shows no proxy secret" do
      secret = <<0xDD, "sixteen bytes!!!">>
      # A listener that never answers: the session connects and waits.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      proxy = {:mtproxy, @localhost, port, secret}
      {:ok, session} = Session.start_link(host: @localhost, port: port, dc: 2, proxy: proxy)
      refute inspect(:sys.get_state(session)) =~ "sixteen"
      refute inspect(:sys.get_status(session)) =~ "sixteen"
    end
  end

  describe "SOCKS5" do
    test "a session reaches the DC through the proxy, IPv4 target" do
      dc = start_dc()
      proxy = FakeProxy.socks5({@localhost, dc.port})
      session = session(dc, proxy: {:socks5, @localhost, proxy, []})

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:fake_socks5, %{methods: [0], target: {@localhost, port}}}
      assert port == dc.port
    end

    test "with a username and password; a host name and an IPv6 address as targets" do
      dc = start_dc()
      proxy = FakeProxy.socks5({@localhost, dc.port}, auth: {"ana", "s3cret"})
      opts = [username: "ana", password: "s3cret"]

      for host <- [~c"dc2.example", {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}] do
        {:ok, session} =
          Session.start_link(
            host: host,
            port: dc.port,
            dc: 2,
            auth_key: dc.auth,
            proxy: {:socks5, @localhost, proxy, opts}
          )

        assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
        assert_received {:fake_socks5, %{methods: [0, 2], target: {target, _port}}}
        assert target in ["dc2.example", host]
        # The fake DC serves one connection at a time.
        :ok = :gen_statem.stop(session)
      end
    end

    test "a wrong password, a refused CONNECT and a dead proxy: the owner hears why" do
      dc = start_dc()
      wrong = FakeProxy.socks5({@localhost, dc.port}, auth: {"ana", "right"})
      refused = FakeProxy.socks5({@localhost, dc.port}, reply: 5)
      {:ok, closed} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, dead} = :inet.port(closed)
      :ok = :gen_tcp.close(closed)

      cases = [
        {{:socks5, @localhost, wrong, username: "ana", password: "wrong"}, :auth_failed},
        {{:socks5, @localhost, refused, []}, :connection_refused},
        # A SOCKS4 server's version byte: an error, not a crash.
        {{:socks5, @localhost, FakeProxy.socks5(nil, greeting: <<4, 0>>), []}, :bad_reply}
      ]

      for {proxy, reason} <- cases do
        _session = session(dc, proxy: proxy)

        assert_receive {:telixir_mtproto, _session,
                        {:disconnected, {:socket, {:socks5, ^reason}}}},
                       2_000
      end

      _session = session(dc, proxy: {:socks5, @localhost, dead, []})
      # Windows retries a refused connection for about 2 s before giving up.
      assert_receive {:telixir_mtproto, _session, {:disconnected, {:socket, :econnrefused}}},
                     5_000
    end

    test "one deadline for the whole handshake: a proxy that drips its replies can't stretch it" do
      # Each reply comes 500 ms after the last, inside a per-reply timeout of 1 s: three of them
      # take 1.5 s, past the 1 s the handshake has in all. The gaps are wide for slow CI machines.
      replies = [<<5, 0>>, <<5, 0, 0, 1>>, <<127, 0, 0, 1, 0, 80>>]
      port = dripping_proxy(replies, 500)
      proxy = {:socks5, @localhost, port, []}
      started = System.monotonic_time(:millisecond)
      assert {:error, :timeout} = Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000)

      assert System.monotonic_time(:millisecond) - started < 1_450
    end

    test "every reply shape: methods, CONNECT codes and bound address types" do
      ok = <<5, 0>>

      cases = [
        # Bound addresses: IPv6 (16 bytes) and a host name (its length first), then the port.
        {[ok, <<5, 0, 0, 4>>, <<0::128, 0, 80>>], :ok},
        {[ok, <<5, 0, 0, 3>>, <<3>>, "abc", <<0, 80>>], :ok},
        {[ok, <<5, 0, 0, 9>>], {:error, {:socks5, :bad_reply}}},
        # A CONNECT answer that isn't SOCKS5.
        {[ok, <<4, 0, 0, 1>>], {:error, {:socks5, :bad_reply}}},
        # No method we offered, or one we didn't.
        {[<<5, 0xFF>>], {:error, {:socks5, :no_acceptable_auth}}},
        {[<<5, 7>>], {:error, {:socks5, :bad_reply}}},
        # The proxy hangs up mid-handshake.
        {[ok, :close], {:error, {:socks5, :closed}}}
      ]

      for {replies, wanted} <- cases do
        proxy = {:socks5, @localhost, dripping_proxy(replies, 0), []}
        result = Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000)
        assert outcome(result) == wanted, inspect(replies)
      end
    end

    test "CONNECT failure codes map to their RFC 1928 names; an unknown one is :bad_reply" do
      names = [
        general_failure: 1,
        not_allowed: 2,
        network_unreachable: 3,
        host_unreachable: 4,
        connection_refused: 5,
        ttl_expired: 6,
        command_not_supported: 7,
        address_type_not_supported: 8,
        bad_reply: 99
      ]

      for {name, code} <- names do
        replies = [<<5, 0>>, <<5, code, 0, 1>>]
        proxy = {:socks5, @localhost, dripping_proxy(replies, 0), []}
        result = Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000)
        assert result == {:error, {:socks5, name}}
      end
    end

    test "IPv6 and host name targets connect; a closed proxy during login is an error" do
      replies = [<<5, 0>>, <<5, 0, 0, 1>>, <<127, 0, 0, 1, 0, 80>>]

      for target <- [{{0, 0, 0, 0, 0, 0, 0, 1}, 443}, {~c"dc.example", 443}] do
        proxy = {:socks5, @localhost, dripping_proxy(replies, 0), []}
        assert {:ok, socket} = Socks5.connect(proxy, target, [:binary], 1_000)
        :ok = :gen_tcp.close(socket)
      end

      # Username and password asked for, then the proxy hangs up before answering them.
      port = dripping_proxy([<<5, 2>>, :close], 0)
      proxy = {:socks5, @localhost, port, username: "ana", password: "pw"}

      assert Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000) ==
               {:error, {:socks5, :closed}}
    end

    test "a proxy hanging up mid-handshake is {:socks5, :closed}, however the socket says it" do
      # Read, answered, closed: the client's next send or recv sees :closed, or a reset or
      # abort, depending on timing and the OS. 50 tries hit more than one of those.
      for _try <- 1..50 do
        proxy = {:socks5, @localhost, closing_proxy(), username: "ana", password: "pw"}

        assert Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000) ==
                 {:error, {:socks5, :closed}}
      end
    end

    test "a proxy that accepts and never answers times out within the deadline" do
      proxy = {:socks5, @localhost, dripping_proxy([], 0), []}
      started = System.monotonic_time(:millisecond)
      assert {:error, :timeout} = Socks5.connect(proxy, {@localhost, 443}, [:binary], 500)
      assert System.monotonic_time(:millisecond) - started < 950
    end

    test "a proxy that answers in time connects, with the time left for each reply" do
      replies = [<<5, 0>>, <<5, 0, 0, 1>>, <<127, 0, 0, 1, 0, 80>>]
      proxy = {:socks5, @localhost, dripping_proxy(replies, 20), []}
      assert {:ok, socket} = Socks5.connect(proxy, {@localhost, 443}, [:binary], 1_000)

      :ok = :gen_tcp.close(socket)
    end
  end

  describe "obfuscated and MTProxy" do
    test "obfuscated to the DC: the intermediate tag and the DC in the header" do
      dc = start_dc()
      proxy = FakeProxy.obfuscated({@localhost, dc.port})

      {:ok, session} =
        Session.start_link(
          host: @localhost,
          port: proxy,
          dc: 2,
          test: true,
          auth_key: dc.auth,
          obfuscated: true
        )

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:fake_obfuscated, %{tag: <<0xEE, 0xEE, 0xEE, 0xEE>>, dc: 10_002}}
    end

    test "an MTProxy with a plain secret" do
      dc = start_dc()
      secret = :crypto.strong_rand_bytes(16)
      proxy = FakeProxy.obfuscated({@localhost, dc.port}, secret: secret)
      session = session(dc, proxy: {:mtproxy, @localhost, proxy, secret})

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:fake_obfuscated, %{tag: <<0xEE, 0xEE, 0xEE, 0xEE>>, dc: 2}}
    end

    test "an MTProxy with a dd secret: padded both ways, many messages, the key exchange too" do
      dc = FakeDC.start(nil, fn message, _conn -> [{:send, result(message, @nearest)}] end)
      secret = :crypto.strong_rand_bytes(16)
      proxy = FakeProxy.obfuscated({@localhost, dc.port}, secret: secret)

      {:ok, session} =
        Session.start_link(
          host: @localhost,
          port: dc.port,
          dc: 4,
          media: true,
          rsa_keys: [FakeServer.rsa().public],
          proxy: {:mtproxy, @localhost, proxy, <<0xDD, secret::binary>>}
        )

      for _call <- 1..20 do
        assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      end

      assert_received {:fake_obfuscated, %{tag: <<0xDD, 0xDD, 0xDD, 0xDD>>, dc: -4}}
    end

    test "a wrong secret never gets through" do
      dc = start_dc()
      proxy = FakeProxy.obfuscated({@localhost, dc.port}, secret: <<1::128>>)
      session = session(dc, proxy: {:mtproxy, @localhost, proxy, <<2::128>>})

      # The session's own deadline and the call's timeout are both 500 ms: either may come first.
      result =
        try do
          Session.invoke(session, %{_: :"help.getNearestDc"}, 500)
        catch
          :exit, {:timeout, _call} -> :call_timed_out
        end

      assert result in [:call_timed_out, {:error, Error.new(:timeout)}]

      assert_received {:fake_obfuscated, %{tag: tag}}
      refute tag == <<0xEE, 0xEE, 0xEE, 0xEE>>
    end

    test "SOCKS5 to an obfuscated DC" do
      dc = start_dc()
      obfuscating = FakeProxy.obfuscated({@localhost, dc.port})
      socks = FakeProxy.socks5({@localhost, obfuscating})

      session =
        session(dc, port: obfuscating, proxy: {:socks5, @localhost, socks, []}, obfuscated: true)

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:fake_socks5, _request}
      assert_received {:fake_obfuscated, %{tag: <<0xEE, 0xEE, 0xEE, 0xEE>>, dc: 2}}
    end
  end

  describe "fake-TLS MTProxy" do
    test "the key exchange and many calls, with requests and answers over many records" do
      big = :crypto.strong_rand_bytes(100_000)

      dc =
        FakeDC.start(nil, fn message, _conn ->
          answer =
            if byte_size(message.body) > 50_000, do: %{@nearest | country: big}, else: @nearest

          [{:send, result(message, answer)}]
        end)

      secret = :crypto.strong_rand_bytes(16)
      obfuscating = FakeProxy.obfuscated({@localhost, dc.port}, secret: secret)
      front = FakeProxy.fake_tls({@localhost, obfuscating}, secret: secret, domain: "example.com")

      {:ok, session} =
        Session.start_link(
          host: @localhost,
          port: dc.port,
          dc: 4,
          rsa_keys: [FakeServer.rsa().public],
          proxy: {:mtproxy, @localhost, front, <<0xEE, secret::binary, "example.com">>}
        )

      for _call <- 1..20 do
        assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      end

      # 100 KB each way: about 35 of the client's records, and 7 of the proxy's.
      part = %{_: :"upload.saveFilePart", file_id: 1, file_part: 0, bytes: big}
      assert Session.invoke(session, part) == {:ok, %{@nearest | country: big}}

      assert_received {:fake_tls, %{domain?: true, size: size}}
      assert size > 1_500
      assert_received {:fake_obfuscated, %{tag: <<0xDD, 0xDD, 0xDD, 0xDD>>, dc: 4}}
    end

    test "a client without the secret gets nothing" do
      dc = start_dc()
      obfuscating = FakeProxy.obfuscated({@localhost, dc.port}, secret: <<1::128>>)
      front = FakeProxy.fake_tls({@localhost, obfuscating}, secret: <<1::128>>, domain: "a.b")
      opts = [proxy: {:mtproxy, @localhost, front, <<0xEE, 2::128, "a.b">>}]

      assert Transport.connect(@localhost, dc.port, opts, [:binary], 2_000) ==
               {:error, {:fake_tls, :closed}}

      assert_receive {:fake_tls, %{domain?: true}}
    end

    test "a proxy that doesn't have the secret, or doesn't speak TLS, is refused" do
      for answer <- [:forged, :garbage] do
        front =
          FakeProxy.fake_tls({@localhost, 1}, secret: <<1::128>>, domain: "a.b", answer: answer)

        opts = [proxy: {:mtproxy, @localhost, front, <<0xEE, 1::128, "a.b">>}]

        assert Transport.connect(@localhost, 443, opts, [:binary], 2_000) ==
                 {:error, {:fake_tls, :bad_answer}}
      end
    end

    test "a proxy that never answers: the connect timeout covers the handshake" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      opts = [proxy: {:mtproxy, @localhost, port, <<0xEE, 1::128, "a.b">>}]

      assert Transport.connect(@localhost, 443, opts, [:binary], 300) == {:error, :timeout}
    end

    test "a record that isn't application data drops the connection" do
      dc = start_dc()
      secret = :crypto.strong_rand_bytes(16)
      obfuscating = FakeProxy.obfuscated({@localhost, dc.port}, secret: secret)

      front =
        FakeProxy.fake_tls({@localhost, obfuscating}, secret: secret, domain: "a.b", then: :alert)

      _session =
        session(dc, proxy: {:mtproxy, @localhost, front, <<0xEE, secret::binary, "a.b">>})

      assert_receive {:telixir_mtproto, _session, {:disconnected, {:transport, :tls_record}}},
                     5_000
    end

    test "records are taken apart however the bytes arrive" do
      header = <<0::512>>
      # Two streams from one header: CTR, so the second undoes the first.
      {_sent, streams} = Obfuscated.start(header, <<0xDD, 0xDD, 0xDD, 0xDD>>, 2, nil)
      plain = :crypto.strong_rand_bytes(7_000)
      encrypted = :crypto.crypto_update(streams.encrypt, plain)
      records = FakeTls.wrap([encrypted])
      wire = IO.iodata_to_binary(records)

      for cut <- [1, 4, 5, 6, 2_883, 2_884, 6_000] do
        {first, second} = :erlang.split_binary(wire, cut)
        {_sent, fresh} = Obfuscated.start(header, <<0xDD, 0xDD, 0xDD, 0xDD>>, 2, nil)
        transport = %Transport{codec: :padded, decrypt: fresh.encrypt, tls: <<>>}
        {:ok, one, waiting} = Transport.receive(transport, first)
        {:ok, two, done} = Transport.receive(waiting, second)
        assert one <> two == plain
        assert done.tls == <<>>
      end
    end

    test "the client's records carry at most 2878 bytes, the header alone in the first" do
      secret = <<1::128>>
      proxy = {:mtproxy, @localhost, 443, <<0xEE, secret::binary, "a.b">>}
      {opening, transport} = Transport.start(proxy, dc: 2)

      assert <<20, 3, 3, 0, 1, 1, 23, 3, 3, 64::16, _header::binary-64>> =
               IO.iodata_to_binary(opening)

      packet = :crypto.strong_rand_bytes(10_000)
      frame = Transport.frame(transport, packet)
      framed = IO.iodata_to_binary(frame)
      sizes = record_sizes(framed)
      assert Enum.all?(sizes, &(&1 <= 2_878))
      assert Enum.sum(sizes) >= 10_004
    end

    test "secrets: a domain is required and must be a host name; inspect shows none" do
      for domain <- ["example.com", "a", :binary.copy("a", 182), "xn--80ak6aa92e.com"] do
        ok = <<0xEE, 1::128, domain::binary>>
        assert :ok = Transport.validate!(proxy: {:mtproxy, @localhost, 443, ok})
      end

      for domain <- ["", "spaces here", :binary.copy("a", 183), "host:443", "é.com"] do
        assert_raise ArgumentError, ~r/0xee, 16 bytes and a domain/, fn ->
          Transport.validate!(
            proxy: {:mtproxy, @localhost, 443, <<0xEE, 1::128, domain::binary>>}
          )
        end
      end

      # Nothing listens there: the session fails to connect and waits to retry.
      {:ok, closed} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(closed)
      :ok = :gen_tcp.close(closed)
      secret = <<0xEE, "sixteen bytes!!!", "example.com">>
      proxy = {:mtproxy, @localhost, port, secret}
      {:ok, session} = Session.start_link(host: @localhost, port: port, dc: 2, proxy: proxy)
      refute inspect(:sys.get_state(session)) =~ "sixteen"
    end
  end

  describe "fallback addresses" do
    test "a dead address gives way to the next one, which is kept" do
      dc = start_dc()
      {:ok, closed} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, dead} = :inet.port(closed)
      :ok = :gen_tcp.close(closed)

      session = session(dc, port: dead, fallbacks: [{@localhost, dc.port}])
      assert Session.invoke(session, %{_: :"help.getNearestDc"}, 10_000) == {:ok, @nearest}

      state = data(session)
      assert {state.port, state.fallbacks} == {dc.port, [{@localhost, dead}]}

      :ok = Session.set_fallbacks(session, [{@localhost, dc.port}, {~c"other", 443}])
      assert data(session).fallbacks == [{~c"other", 443}]
    end

    test "must be {host, port} pairs" do
      assert_raise ArgumentError, ~r/:fallbacks/, fn ->
        Session.start_link(host: @localhost, fallbacks: [{@localhost, 0}])
      end

      # Not a literal: the compiler's type check would flag it.
      not_a_list = Enum.random([:none])

      assert_raise ArgumentError, ~r/:fallbacks/, fn ->
        Session.set_fallbacks(self(), not_a_list)
      end
    end
  end

  defp data(session) do
    {_state, data} = :sys.get_state(session)
    data
  end

  defp mtproxy_secret(<<>>), do: nil
  defp mtproxy_secret(<<0xDD, secret::binary-16>>), do: secret
  defp mtproxy_secret(<<secret::binary-16>>), do: secret

  defp in_two(stream, bytes) do
    half = div(byte_size(bytes), 2)
    {first, second} = :erlang.split_binary(bytes, half)
    :crypto.crypto_update(stream, first) <> :crypto.crypto_update(stream, second)
  end

  defp start_dc do
    auth = FakeDC.auth_result()

    dc =
      FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

    Map.put(dc, :auth, auth)
  end

  defp session(dc, opts) do
    {port, opts} = Keyword.pop(opts, :port, dc.port)
    base = [host: @localhost, port: port, dc: 2, auth_key: dc.auth]
    {:ok, session} = Session.start_link(base ++ opts)
    session
  end

  defp record_sizes(<<23, 3, 3, size::16, _payload::binary-size(size), rest::binary>>),
    do: [size | record_sizes(rest)]

  defp record_sizes(<<>>), do: []

  defp result(message, object), do: FakeDC.rpc_result(message.msg_id, FakeDC.encode(object))

  # A SOCKS5 proxy that sends each reply `gap` ms after the last, whatever the client says.
  defp dripping_proxy(replies, gap) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)

    _pid =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listener)
        Enum.each(replies, &drip(client, &1, gap))
        Process.sleep(:infinity)
      end)

    port
  end

  # Reads the greeting, asks for a password, and hangs up.
  defp closing_proxy do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)

    _pid =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listener)
        {:ok, _greeting} = :gen_tcp.recv(client, 0, 1_000)
        :ok = :gen_tcp.send(client, <<5, 2>>)
        :ok = :gen_tcp.close(client)
      end)

    port
  end

  # A connected socket comes back as :ok (and is closed); an error as itself.
  defp outcome({:ok, socket}), do: :gen_tcp.close(socket)
  defp outcome(error), do: error

  defp drip(client, :close, _gap), do: :gen_tcp.close(client)

  defp drip(client, reply, gap) do
    Process.sleep(gap)
    _sent = :gen_tcp.send(client, reply)
  end
end
