defmodule Telixir.MTProto.FakeProxy do
  @moduledoc """
  Local proxies in front of an `Telixir.MTProto.FakeDC`, for the transport tests:

    * `socks5/2` - a SOCKS5 proxy (RFC 1928, with RFC 1929 passwords). It reports
      `{:fake_socks5, %{methods: ..., target: {host, port}}}` to the test, then relays.
    * `obfuscated/2` - the server side of an obfuscated connection, as Telegram or an MTProxy
      runs it: it reads the 64-byte header, derives the keys (mixing in the `:secret`),
      reports `{:fake_obfuscated, %{tag: tag, dc: dc}}`, then relays to the fake DC over the
      plain intermediate transport, or closes the connection when the tag is unknown (as a
      wrong secret gives). With the padded tag, it takes the client's padding off
      before relaying, and pads each answer with 5 to 15 bytes, more than the client itself
      ever adds.

    * `fake_tls/2` - the fake-TLS front of an MTProxy with an `ee` secret: it checks the
      ClientHello's HMAC and time, reports `{:fake_tls, %{domain?: ..., size: ...}}`, answers
      with a ServerHello signed with the secret, then takes the client's records apart and
      relays their payloads to `upstream` (an `obfuscated/2` proxy with the same secret),
      wrapping what comes back in records.

  Every connection goes to `upstream` (`{host, port}`), whatever the client asked for.
  """

  alias Telixir.MTProto.Transport
  alias Telixir.MTProto.Transport.FakeTls
  alias Telixir.MTProto.Transport.Intermediate

  @doc """
  Starts a SOCKS5 proxy. Options: `:auth` (`{user, pass}` required), `:reply` (a failure
  code to answer CONNECT with), `:greeting` (bytes to answer the greeting with instead, then
  close: a server that isn't SOCKS5).
  """
  @spec socks5({tuple(), :inet.port_number()}, keyword()) :: :inet.port_number()
  def socks5(upstream, opts \\ []),
    do: listen(fn client -> socks5_serve(client, upstream, opts) end)

  @doc "Starts an obfuscating proxy. Option: `:secret` (16 bytes)."
  @spec obfuscated({tuple(), :inet.port_number()}, keyword()) :: :inet.port_number()
  def obfuscated(upstream, opts \\ []),
    do: listen(fn client -> obfuscated_serve(client, upstream, opts) end)

  @doc """
  Starts a fake-TLS front. Options: `:secret` (16 bytes), `:domain`; `:answer` -
  `:forged` to sign the ServerHello with another secret, `:garbage` to answer with bytes that
  aren't TLS; `:then` - `:alert` to send a TLS alert record once the client's first record
  arrives.
  """
  @spec fake_tls({tuple(), :inet.port_number()}, keyword()) :: :inet.port_number()
  def fake_tls(upstream, opts),
    do: listen(fn client -> fake_tls_serve(client, upstream, opts) end)

  defp listen(serve) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept(listener, fn client -> serve.({client, test}) end) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    port
  end

  defp accept(listener, serve) do
    case :gen_tcp.accept(listener) do
      {:ok, client} ->
        pid = spawn(fn -> receive(do: (:go -> serve.(client))) end)
        :ok = :gen_tcp.controlling_process(client, pid)
        send(pid, :go)
        accept(listener, serve)

      {:error, _closed} ->
        :ok
    end
  end

  # --- SOCKS5 ---------------------------------------------------------------------------------

  defp socks5_serve({client, _test}, _upstream, greeting: bytes) do
    _methods = socks5_methods(client)
    :ok = :gen_tcp.send(client, bytes)
    :gen_tcp.close(client)
  end

  defp socks5_serve({client, test}, upstream, opts) do
    methods = socks5_methods(client)

    with :ok <- socks5_auth(client, methods, Keyword.get(opts, :auth)),
         {:ok, target} <- socks5_request(client) do
      send(test, {:fake_socks5, %{methods: methods, target: target}})
      socks5_reply(client, upstream, Keyword.get(opts, :reply))
    end
  end

  defp socks5_methods(client) do
    {:ok, <<5, count>>} = :gen_tcp.recv(client, 2)
    {:ok, methods} = :gen_tcp.recv(client, count)
    :binary.bin_to_list(methods)
  end

  defp socks5_reply(client, upstream, nil) do
    :ok = :gen_tcp.send(client, <<5, 0, 0, 1, 127, 0, 0, 1, 1080::16>>)
    relay(client, upstream, & &1, & &1, <<>>)
  end

  defp socks5_reply(client, _upstream, code) do
    :gen_tcp.send(client, <<5, code, 0, 1, 0, 0, 0, 0, 0::16>>)
    :gen_tcp.close(client)
  end

  defp socks5_auth(client, methods, nil) do
    true = 0 in methods
    :gen_tcp.send(client, <<5, 0>>)
  end

  defp socks5_auth(client, methods, {user, pass}) do
    if 2 in methods do
      :ok = :gen_tcp.send(client, <<5, 2>>)
      {:ok, <<1, user_size>>} = :gen_tcp.recv(client, 2)
      {:ok, given_user} = :gen_tcp.recv(client, user_size)
      {:ok, <<pass_size>>} = :gen_tcp.recv(client, 1)
      {:ok, given_pass} = :gen_tcp.recv(client, pass_size)
      status = if {given_user, given_pass} == {user, pass}, do: 0, else: 1
      :ok = :gen_tcp.send(client, <<1, status>>)
      if status == 0, do: :ok, else: refuse(client)
    else
      :gen_tcp.send(client, <<5, 0xFF>>)
      refuse(client)
    end
  end

  defp refuse(client) do
    :gen_tcp.close(client)
    {:error, :refused}
  end

  defp socks5_request(client) do
    {:ok, <<5, 1, 0, type>>} = :gen_tcp.recv(client, 4)

    host =
      case type do
        1 ->
          {:ok, <<a, b, c, d>>} = :gen_tcp.recv(client, 4)
          {a, b, c, d}

        4 ->
          {:ok, bytes} = :gen_tcp.recv(client, 16)
          List.to_tuple(for <<part::16 <- bytes>>, do: part)

        3 ->
          {:ok, <<size>>} = :gen_tcp.recv(client, 1)
          {:ok, name} = :gen_tcp.recv(client, size)
          name
      end

    {:ok, <<port::16>>} = :gen_tcp.recv(client, 2)
    {:ok, {host, port}}
  end

  # --- obfuscation (server side) --------------------------------------------------------------

  defp obfuscated_serve({client, test}, upstream, opts) do
    secret = Keyword.get(opts, :secret)

    {:ok, <<_skip::binary-8, keys::binary-48, _rest::binary-8>> = header} =
      :gen_tcp.recv(client, 64)

    <<client_key::binary-32, client_iv::binary-16>> = keys
    <<server_key::binary-32, server_iv::binary-16>> = reverse(keys)
    from_client = stream(client_key, client_iv, secret)
    to_client = stream(server_key, server_iv, secret)

    <<_plain::binary-56, tag::binary-4, dc::little-signed-16, _random::binary-2>> =
      :crypto.crypto_update(from_client, header)

    send(test, {:fake_obfuscated, %{tag: tag, dc: dc}})

    # A wrong secret decrypts to a random tag: closed, as Telegram and MTProxies do.
    if tag in [<<0xEE, 0xEE, 0xEE, 0xEE>>, <<0xDD, 0xDD, 0xDD, 0xDD>>],
      do: relay_obfuscated(client, upstream, tag, {from_client, to_client}),
      else: :gen_tcp.close(client)
  end

  defp relay_obfuscated(client, upstream, tag, {from_client, to_client}) do
    padded? = tag == <<0xDD, 0xDD, 0xDD, 0xDD>>

    up = fn bytes ->
      plain = :crypto.crypto_update(from_client, bytes)
      if padded?, do: {:reframe, plain}, else: plain
    end

    down = fn bytes ->
      out = if padded?, do: {:pad, bytes}, else: bytes
      {:encrypt, to_client, out}
    end

    relay(client, upstream, up, down, Intermediate.tag())
  end

  defp stream(key, iv, nil), do: :crypto.crypto_init(:aes_256_ctr, key, iv, true)

  defp stream(key, iv, secret),
    do: :crypto.crypto_init(:aes_256_ctr, :crypto.hash(:sha256, [key, secret]), iv, true)

  defp reverse(bytes) do
    bytes
    |> :binary.bin_to_list()
    |> Enum.reverse()
    |> :binary.list_to_bin()
  end

  # --- fake-TLS (server side) -----------------------------------------------------------------

  defp fake_tls_serve({client, test}, upstream, opts) do
    {:ok, <<22, 3, 1, length::16>> = header} = :gen_tcp.recv(client, 5)
    {:ok, body} = :gen_tcp.recv(client, length)
    hello = header <> body
    <<_head::binary-11, client_random::binary-32, _rest::binary>> = hello
    domain? = :binary.match(hello, Keyword.fetch!(opts, :domain)) != :nomatch
    send(test, {:fake_tls, %{domain?: domain?, size: byte_size(hello)}})

    # A client without the secret, or with a clock far off, gets nothing: the connection closes.
    if signed?(hello, Keyword.fetch!(opts, :secret)),
      do: fake_tls_answer(client, client_random, upstream, opts),
      else: :gen_tcp.close(client)
  end

  defp signed?(<<head::binary-11, client_random::binary-32, rest::binary>>, secret) do
    <<mac::binary-28, last::little-32>> =
      :crypto.mac(:hmac, :sha256, secret, [head, <<0::256>>, rest])

    <<given::binary-28, stamped::little-32>> = client_random
    time = Bitwise.bxor(last, stamped)
    given == mac and abs(time - System.os_time(:second)) < 120
  end

  defp fake_tls_answer(client, _client_random, _upstream, %{answer: :garbage}) do
    :ok = :gen_tcp.send(client, "HTTP/1.1 400 Bad Request\r\n\r\n")
    :gen_tcp.close(client)
  end

  defp fake_tls_answer(client, client_random, upstream, opts) when is_list(opts),
    do: fake_tls_answer(client, client_random, upstream, Map.new(opts))

  defp fake_tls_answer(client, client_random, upstream, opts) do
    server_hello = <<2, 0, 0, 118, 3, 3, 0::256, :crypto.strong_rand_bytes(86)::binary>>
    data = :crypto.strong_rand_bytes(1_000)

    answer =
      <<22, 3, 3, byte_size(server_hello)::16, server_hello::binary, 20, 3, 3, 0, 1, 1, 23, 3, 3,
        byte_size(data)::16, data::binary>>

    key = if opts[:answer] == :forged, do: :crypto.strong_rand_bytes(16), else: opts.secret
    <<head::binary-11, _zero::binary-32, rest::binary>> = answer
    server_random = :crypto.mac(:hmac, :sha256, key, [client_random, answer])
    :ok = :gen_tcp.send(client, [head, server_random, rest])

    case {:gen_tcp.recv(client, 6, 5_000), Map.get(opts, :then)} do
      {{:ok, <<20, 3, 3, 0, 1, 1>>}, :alert} ->
        {:ok, _record} = :gen_tcp.recv(client, 0, 5_000)
        :ok = :gen_tcp.send(client, <<21, 3, 3, 0, 2, 2, 40>>)
        Process.sleep(1_000)
        :gen_tcp.close(client)

      {{:ok, <<20, 3, 3, 0, 1, 1>>}, nil} ->
        relay(client, upstream, &{:untls, &1}, &{:tls, &1}, <<>>)

      _other ->
        :gen_tcp.close(client)
    end
  end

  # --- relaying -------------------------------------------------------------------------------

  # Client to upstream in this process, upstream to client in another. `up` and `down` turn
  # the bytes read on one side into what's written on the other; `opening` goes upstream
  # first (the plain tag, when the client's own tag was inside its obfuscated header).
  defp relay(client, {host, port}, up, down, opening) do
    {:ok, server} = :gen_tcp.connect(host, port, [:binary, packet: :raw, active: false])
    :ok = :gen_tcp.send(server, opening)
    parent = self()

    reader =
      spawn(fn ->
        receive(do: (:go -> pump(server, client, down, <<>>)))
        send(parent, :closed)
      end)

    :ok = :gen_tcp.controlling_process(server, reader)
    send(reader, :go)
    pump(client, server, up, <<>>)
    :gen_tcp.close(server)
    :gen_tcp.close(client)
  end

  defp pump(from, to, convert, buffer) do
    case :gen_tcp.recv(from, 0) do
      {:ok, bytes} ->
        {out, rest} = output(convert.(bytes), buffer)

        case :gen_tcp.send(to, out) do
          :ok -> pump(from, to, convert, rest)
          {:error, _closed} -> :ok
        end

      {:error, _closed} ->
        :gen_tcp.close(to)
    end
  end

  # Padded from the client: whole frames, each unpadded and framed plainly for the fake DC.
  defp output({:reframe, plain}, buffer) do
    {:ok, packets, rest} = Intermediate.split(buffer <> plain)
    unpadded = Transport.unpad(%Transport{codec: :padded}, packets)
    {Enum.map(unpadded, &Intermediate.frame/1), rest}
  end

  # To a padded client: each frame from the fake DC gets 5-15 bytes of padding.
  defp output({:encrypt, stream, {:pad, plain}}, buffer) do
    {:ok, packets, rest} = Intermediate.split(buffer <> plain)

    framed =
      for packet <- packets do
        padding = :crypto.strong_rand_bytes(4 + :rand.uniform(11))
        Intermediate.frame([raw(packet), padding])
      end

    {:crypto.crypto_update(stream, framed), rest}
  end

  defp output({:encrypt, stream, plain}, buffer),
    do: {:crypto.crypto_update(stream, buffer <> plain), <<>>}

  # Records from a fake-TLS client: their payloads, whole or not, go upstream as they come.
  defp output({:untls, bytes}, buffer) do
    {:ok, payloads, rest} = FakeTls.unwrap(bytes, buffer)
    {payloads, rest}
  end

  # To a fake-TLS client: in records of up to 16 KiB, as a server sends them.
  defp output({:tls, bytes}, buffer), do: {records(bytes, []), buffer}

  defp output(plain, buffer), do: {buffer <> plain, <<>>}

  defp records(<<part::binary-size(16_384), rest::binary>>, done),
    do: records(rest, [[<<23, 3, 3, 16_384::16>>, part] | done])

  defp records(<<>>, done), do: :lists.reverse(done)

  defp records(tail, done),
    do: :lists.reverse([[<<23, 3, 3, byte_size(tail)::16>>, tail] | done])

  defp raw({:transport_error, code}), do: <<code::little-signed-32>>
  defp raw(packet), do: packet
end
