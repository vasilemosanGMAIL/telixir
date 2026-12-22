defmodule Telixir.MTProto.Transport.FakeTls do
  @moduledoc """
  Fake-TLS: how an MTProxy with an `ee` secret is reached, so that the connection looks like a
  browser's HTTPS session to the proxy's domain.

  **Handshake.** The client sends a TLS 1.3 ClientHello shaped like current Chrome's (the
  extensions in a random order, GREASE values, an X25519MLKEM768 key share, a GREASE ECH),
  with the domain as its SNI. Its 32-byte `random` is an HMAC-SHA256, keyed with the secret,
  of the whole hello with that field zeroed, its last 4 bytes XORed with the Unix time
  (little-endian): that's how the proxy knows a client that has the secret. The proxy answers
  with a ServerHello record, then a ChangeCipherSpec and an application data record; the
  ServerHello's `random` must be the HMAC of the client's random followed by the whole answer
  (that field zeroed), or the proxy isn't the one with the secret, and the connection is
  dropped.

  **Records.** Then the client sends a ChangeCipherSpec, and everything else both ways goes
  in TLS application data records (`17 03 03`, then the length): the bytes of an obfuscated
  connection (`Telixir.MTProto.Transport.Obfuscated`) keyed with the secret, over the padded
  intermediate transport. The client's records carry at most 2878 bytes, as Telegram's apps
  send; the first carries the 64-byte obfuscation header alone.

  The hello follows mtcute's (which follows TDLib's), byte for byte from the same random
  bytes: `test/fixtures/fake_tls_vectors.txt`.
  """

  @record_size 2878
  @change_cipher_spec <<20, 3, 3, 0, 1, 1>>
  @max_domain 182
  # Curve25519's prime: the fake key shares are points on it, as real ones are.
  @p 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFED

  @typedoc "A source of random bytes: called with a byte count."
  @type random :: (pos_integer() -> binary())

  @doc """
  Whether `domain` can go in a hello: 1 to 182 bytes of a host name's characters.

      iex> Telixir.MTProto.Transport.FakeTls.valid_domain?("example.com")
      true
      iex> Telixir.MTProto.Transport.FakeTls.valid_domain?("not a domain")
      false
  """
  @spec valid_domain?(binary()) :: boolean()
  def valid_domain?(domain) when byte_size(domain) in 1..@max_domain,
    do: domain =~ ~r/\A[A-Za-z0-9.-]+\z/

  def valid_domain?(_domain), do: false

  @doc """
  Connects to the proxy at `host`:`port` and does the handshake for `secret` (16 bytes) and
  `domain`, then applies `socket_options`'s `:active` mode. `timeout` covers all of it.
  Errors: `{:fake_tls, :bad_answer}` (not a TLS answer, or not from a proxy with the
  secret), `{:fake_tls, :closed}`, or the socket's own.
  """
  @spec connect(
          :inet.socket_address() | :inet.hostname(),
          :inet.port_number(),
          {<<_::128>>, binary()},
          [:gen_tcp.connect_option()],
          timeout()
        ) :: {:ok, :gen_tcp.socket()} | {:error, term()}
  def connect(host, port, {secret, domain}, socket_options, timeout) do
    active = :proplists.get_value(:active, socket_options, true)
    passive = [{:active, false} | List.keydelete(socket_options, :active, 0)]
    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, socket} <- :gen_tcp.connect(host, port, passive, timeout) do
      case handshake(socket, secret, domain, deadline) do
        :ok ->
          :ok = :inet.setopts(socket, active: active)
          {:ok, socket}

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, reason}
      end
    end
  end

  defp handshake(socket, secret, domain, deadline) do
    time = System.os_time(:second)
    hello = hello(secret, domain, time, &:crypto.strong_rand_bytes/1)
    <<_header::binary-11, client_random::binary-32, _rest::binary>> = hello

    with :ok <- :gen_tcp.send(socket, hello),
         {:ok, answer} <- answer(socket, deadline) do
      if answer_valid?(answer, client_random, secret),
        do: :ok,
        else: {:error, {:fake_tls, :bad_answer}}
    end
  end

  # The ServerHello record, then a ChangeCipherSpec and an application data record.
  defp answer(socket, deadline) do
    with {:ok, <<22, 3, 3, length::16>> = header} <- recv(socket, 5, deadline),
         {:ok, server_hello} <- recv(socket, length, deadline),
         {:ok, <<20, 3, 3, 0, 1, 1, 23, 3, 3, size::16>> = middle} <- recv(socket, 11, deadline),
         {:ok, data} <- recv(socket, size, deadline) do
      {:ok, IO.iodata_to_binary([header, server_hello, middle, data])}
    else
      {:ok, _other} -> {:error, {:fake_tls, :bad_answer}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp recv(_socket, 0, _deadline), do: {:ok, <<>>}

  defp recv(socket, size, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(socket, size, left) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :timeout} -> {:error, :timeout}
      {:error, _hung_up} -> {:error, {:fake_tls, :closed}}
    end
  end

  @doc """
  Whether the proxy's `answer` (its first two records, whole) proves it has `secret`, for a
  hello whose random was `client_random`.
  """
  @spec answer_valid?(binary(), <<_::256>>, <<_::128>>) :: boolean()
  def answer_valid?(
        <<head::binary-11, server_random::binary-32, rest::binary>>,
        client_random,
        secret
      ) do
    expected = :crypto.mac(:hmac, :sha256, secret, [client_random, head, <<0::256>>, rest])
    :crypto.hash_equals(expected, server_random)
  end

  def answer_valid?(_answer, _client_random, _secret), do: false

  @doc """
  The ClientHello for `secret` and `domain` at Unix time `time`, drawing its random parts
  from `random` (in the same order as mtcute, for the test vectors).
  """
  @spec hello(<<_::128>>, binary(), integer(), random()) :: binary()
  def hello(secret, domain, time, random) do
    grease = grease(random.(7))
    session_id = random.(32)
    extensions = shuffle(extensions(domain, grease, random), random)

    body = [
      <<3, 3, 0::256, 32>>,
      session_id,
      <<0, 32>>,
      grease(grease, 0),
      <<0x13, 0x01, 0x13, 0x02, 0x13, 0x03, 0xC0, 0x2B, 0xC0, 0x2F, 0xC0, 0x2C, 0xC0, 0x30>>,
      <<0xCC, 0xA9, 0xCC, 0xA8, 0xC0, 0x13, 0xC0, 0x14, 0x00, 0x9C, 0x00, 0x9D, 0x00, 0x2F>>,
      <<0x00, 0x35, 1, 0>>,
      scope([grease(grease, 2), <<0, 0>>, extensions, grease(grease, 3), <<0, 1, 0>>])
    ]

    zeroed = IO.iodata_to_binary([<<22, 3, 1>>, scope([<<1, 0>>, scope(body)])])
    sign(zeroed, secret, time)
  end

  # The random field: the HMAC of the hello, its last 4 bytes XORed with the time.
  defp sign(<<head::binary-11, _zero::binary-32, rest::binary>> = zeroed, secret, time) do
    <<mac::binary-28, last::little-32>> = :crypto.mac(:hmac, :sha256, secret, zeroed)
    stamped = Bitwise.bxor(last, Bitwise.band(time, 0xFFFFFFFF))
    <<head::binary, mac::binary, stamped::little-32, rest::binary>>
  end

  # Seven GREASE values (0x?A), no two neighbours equal.
  defp grease(bytes) do
    values = for <<byte <- bytes>>, do: Bitwise.band(byte, 0xF0) + 0x0A

    values
    |> Enum.chunk_every(2)
    |> Enum.flat_map(&distinct/1)
    |> List.to_tuple()
  end

  defp distinct([same, same]), do: [same, Bitwise.bxor(same, 0x10)]
  defp distinct(pair), do: pair

  defp grease(values, index) do
    value = elem(values, index)
    <<value, value>>
  end

  # Each extension rendered in order (the key share and ECH draw random bytes), then shuffled.
  defp extensions(domain, grease, random) do
    parts = [
      [<<0, 0>>, scope(scope([<<0>>, scope(domain)]))],
      <<0, 5, 0, 5, 1, 0, 0, 0, 0>>,
      [<<0, 10, 0, 12, 0, 10>>, grease(grease, 4), <<17, 236, 0, 29, 0, 23, 0, 24>>],
      <<0, 11, 0, 2, 1, 0>>,
      <<0, 13, 0, 18, 0, 16, 4, 3, 8, 4, 4, 1, 5, 3, 8, 5, 5, 1, 8, 6, 6, 1>>,
      <<0, 16, 0, 14, 0, 12, 2, "h2", 8, "http/1.1">>,
      <<0, 18, 0, 0>>,
      <<0, 23, 0, 0>>,
      <<0, 27, 0, 3, 2, 0, 2>>,
      <<0, 35, 0, 0>>,
      [<<0, 43, 0, 7, 6>>, grease(grease, 6), <<3, 4, 3, 3>>],
      <<0, 45, 0, 2, 1, 1>>,
      key_share(grease, random),
      <<68, 205, 0, 5, 0, 3, 2, "h2">>,
      ech(random),
      <<255, 1, 0, 1, 0>>
    ]

    Enum.map(parts, &IO.iodata_to_binary/1)
  end

  defp key_share(grease, random) do
    ml_kem = ml_kem_768(random)
    hybrid = key(random)
    x25519 = key(random)

    [
      <<0, 51, 4, 239, 4, 237>>,
      grease(grease, 4),
      <<0, 1, 0, 17, 236, 4, 192>>,
      ml_kem,
      hybrid,
      <<0, 29, 0, 32>>,
      x25519
    ]
  end

  # An ML-KEM-768 public key's shape: 384 coefficients below 3329, 12 bits each, then 32 bytes.
  defp ml_kem_768(random) do
    drawn = random.(384 * 8)

    packed =
      for <<a::little-32, b::little-32 <- drawn>>,
        into: <<>>,
        do: pack(rem(a, 3329), rem(b, 3329))

    packed <> random.(32)
  end

  defp pack(a, b) do
    <<Bitwise.band(a, 255), Bitwise.bsr(a, 8) + Bitwise.bsl(Bitwise.band(b, 15), 4),
      Bitwise.bsr(b, 4)>>
  end

  # A point's x on Curve25519, as TDLib draws it: a random x whose y^2 is a square, doubled
  # three times (read big-endian, written little-endian, as TDLib does).
  defp key(random) do
    <<head::binary-31, last>> = random.(32)
    x = :binary.decode_unsigned(<<head::binary, Bitwise.band(last, 127)>>)

    if square?(y2(x)) do
      doubled =
        x
        |> double_x()
        |> double_x()
        |> double_x()

      <<doubled::little-256>>
    else
      key(random)
    end
  end

  # y^2 = x^3 + 486662 x^2 + x, Curve25519's equation.
  defp y2(x) do
    shifted = rem(x + 486_662, @p)
    squared = rem(shifted * x, @p)
    plus_one = rem(squared + 1, @p)
    rem(plus_one * x, @p)
  end

  # x of 2P: (x^2 - 1)^2 / (4 y^2).
  defp double_x(x) do
    denominator = rem(y2(x) * 4, @p)
    root = Integer.mod(rem(x * x, @p) - 1, @p)
    numerator = rem(root * root, @p)
    rem(numerator * pow(denominator, @p - 2), @p)
  end

  defp square?(a), do: pow(a, div(@p - 1, 2)) == 1

  defp pow(base, exponent) do
    base
    |> :crypto.mod_pow(exponent, @p)
    |> :binary.decode_unsigned()
  end

  # A GREASE ECH: random config id and key, and a payload of 144, 176, 208 or 240 bytes.
  defp ech(random) do
    config = random.(1)
    key = random.(32)
    payload = random.(random_int(random, 4) * 32 + 144)
    [<<254, 13>>, scope([<<0, 0, 1, 0, 1>>, config, <<0, 32>>, key, scope(payload)])]
  end

  # Fisher-Yates from the last, as mtcute does.
  defp shuffle(parts, random) do
    tuple = List.to_tuple(parts)

    (tuple_size(tuple) - 1)..1//-1
    |> Enum.reduce(tuple, fn i, acc ->
      j = random_int(random, i + 1)
      swapped = put_elem(acc, i, elem(acc, j))
      put_elem(swapped, j, elem(acc, i))
    end)
    |> Tuple.to_list()
  end

  defp random_int(random, max) do
    <<value::little-32>> = random.(4)
    rem(value, max)
  end

  defp scope(iodata), do: [<<:erlang.iolist_size(iodata)::16>>, iodata]

  @doc """
  What the client sends once the handshake is done, before its first record: a
  ChangeCipherSpec.
  """
  @spec change_cipher_spec() :: <<_::48>>
  def change_cipher_spec, do: @change_cipher_spec

  @doc """
  Wraps bytes to send (a list of binaries) in application data records of at most 2878 bytes.

      iex> [header, payload] = Telixir.MTProto.Transport.FakeTls.wrap(["abc"])
      iex> {IO.iodata_to_binary(header), payload}
      {<<23, 3, 3, 0, 3>>, "abc"}
  """
  @spec wrap([binary()]) :: [binary()]
  def wrap(binaries), do: Enum.flat_map(binaries, &records(&1, []))

  defp records(<<>>, done), do: :lists.reverse(done)

  defp records(<<part::binary-size(@record_size), rest::binary>>, done),
    do: records(rest, [part, <<23, 3, 3, @record_size::16>> | done])

  defp records(part, done),
    do: :lists.reverse([part, <<23, 3, 3, byte_size(part)::16>> | done])

  @doc """
  Takes the records' payloads out of received bytes: `buffer` holds a record not yet whole
  from earlier bytes. Returns the payloads, in order, and the new buffer, or an error for
  anything but an application data record. The payloads aren't joined: they're parts of the
  received binary, and joining them costs more than decrypting them (bench/transport.exs).

      iex> Telixir.MTProto.Transport.FakeTls.unwrap(<<23, 3, 3, 0, 2, "ab", 23, 3, 3, 0, 1, "c", 23>>, <<>>)
      {:ok, ["ab", "c"], <<23>>}
      iex> Telixir.MTProto.Transport.FakeTls.unwrap(<<21, 3, 3, 0, 2, 2, 40>>, <<>>)
      {:error, :tls_record}
  """
  @spec unwrap(binary(), binary()) :: {:ok, [binary()], binary()} | {:error, :tls_record}
  def unwrap(bytes, <<>>), do: unwrap_records(bytes, [])
  def unwrap(bytes, buffer), do: unwrap_records(buffer <> bytes, [])

  defp unwrap_records(<<23, 3, 3, length::16, payload::binary-size(length), rest::binary>>, out),
    do: unwrap_records(rest, [payload | out])

  defp unwrap_records(<<23, 3, 3, _length::16, _part::binary>> = partial, out),
    do: {:ok, :lists.reverse(out), partial}

  defp unwrap_records(partial, out) when byte_size(partial) < 5 do
    if valid_start?(partial),
      do: {:ok, :lists.reverse(out), partial},
      else: {:error, :tls_record}
  end

  defp unwrap_records(_other, _out), do: {:error, :tls_record}

  defp valid_start?(partial),
    do: :binary.longest_common_prefix([partial, <<23, 3, 3>>]) == min(byte_size(partial), 3)
end
