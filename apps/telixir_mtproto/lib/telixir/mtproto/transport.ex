defmodule Telixir.MTProto.Transport do
  @moduledoc """
  How a session reaches its DC and frames its packets: directly, obfuscated, through a SOCKS5
  proxy or through an MTProxy.

  | `:proxy` / `:obfuscated` | Connects to | Stream |
  |---|---|---|
  | none (default) | the DC | intermediate (`Telixir.MTProto.Transport.Intermediate`) |
  | `obfuscated: true` | the DC | intermediate inside obfuscation (`Telixir.MTProto.Transport.Obfuscated`) |
  | `{:socks5, host, port, opts}` | the DC, through the proxy (`Telixir.MTProto.Transport.Socks5`) | as above |
  | `{:mtproxy, host, port, secret}` | the proxy | obfuscation keyed with the secret; padded intermediate for a `dd` secret |
  | `{:mtproxy, host, port, <<0xee, ...>>}` | the proxy, after a fake TLS handshake (`Telixir.MTProto.Transport.FakeTls`) | as `dd`, inside TLS records |

  The plain transport is the fast path: framing adds a 4-byte length and nothing else. The
  obfuscated one adds one AES-256-CTR pass over every byte, each way.

  Options (`t:option/0`, from `Telixir.MTProto.Session`):

    * `:proxy` - `nil`, `{:socks5, host, port, opts}` (opts: `:username` and `:password`,
      both or neither) or `{:mtproxy, host, port, secret}`, where `secret` is the proxy's 16
      bytes, 17 starting with `0xdd` (padded intermediate), or `0xee`, the 16 bytes and the
      domain the connection imitates HTTPS to (fake-TLS, up to 182 bytes of a host name)
    * `:obfuscated` - obfuscate a direct or SOCKS5 connection (default `false`); an MTProxy
      always is
    * `:dc`, `:test`, `:media` - the DC id written in an obfuscated header
    * `:fallbacks` - the DC's other `{host, port}` addresses, which `Telixir.MTProto.Session` tries in
      turn when connecting fails

  The proxy's password and secret are secrets: `inspect/1` of a session doesn't show them.
  """

  alias Telixir.MTProto.Transport.FakeTls
  alias Telixir.MTProto.Transport.Intermediate
  alias Telixir.MTProto.Transport.Obfuscated
  alias Telixir.MTProto.Transport.Socks5

  @intermediate_tag <<0xEE, 0xEE, 0xEE, 0xEE>>
  @padded_tag <<0xDD, 0xDD, 0xDD, 0xDD>>
  # Encrypted frames go through the stream in pieces of at least this many bytes.
  @batch 16_384

  defstruct codec: :intermediate, encrypt: nil, decrypt: nil, tls: nil

  @typedoc """
  One connection's transport state: the codec, the obfuscation streams (`nil` when plain),
  and with fake-TLS, the bytes of a TLS record not yet whole (`nil` otherwise). The streams
  are `:crypto` states: they advance in place, so only `tls` changes while the connection
  lasts.
  """
  @type t :: %__MODULE__{
          codec: :intermediate | :padded,
          encrypt: :crypto.crypto_state() | nil,
          decrypt: :crypto.crypto_state() | nil,
          tls: binary() | nil
        }

  @typedoc "A proxy (see the moduledoc)."
  @type proxy ::
          {:socks5, :inet.socket_address() | :inet.hostname(), :inet.port_number(), keyword()}
          | {:mtproxy, :inet.socket_address() | :inet.hostname(), :inet.port_number(), binary()}

  @typedoc "A DC's address."
  @type address :: {:inet.socket_address() | :inet.hostname(), :inet.port_number()}

  @typedoc "Transport options (see the moduledoc)."
  @type option ::
          {:proxy, proxy() | nil}
          | {:obfuscated, boolean()}
          | {:dc, integer()}
          | {:test, boolean()}
          | {:media, boolean()}
          | {:fallbacks, [address()]}

  @doc """
  Checks transport options, raising `ArgumentError` naming a bad one (never its value).

      iex> Telixir.MTProto.Transport.validate!(proxy: {:mtproxy, ~c"proxy.example", 443, <<0xEE, 1::128>>})
      ** (ArgumentError) invalid :proxy: an MTProxy secret is 16 bytes, 17 starting with 0xdd, or 0xee, 16 bytes and a domain (1-182 bytes of a host name)
  """
  @spec validate!(keyword()) :: :ok
  def validate!(opts) do
    :ok = validate_proxy!(Keyword.get(opts, :proxy))
    :ok = validate_fallbacks!(Keyword.get(opts, :fallbacks, []))

    case Keyword.get(opts, :obfuscated, false) do
      flag when is_boolean(flag) -> :ok
      _other -> raise ArgumentError, "invalid :obfuscated: expected a boolean"
    end
  end

  defp validate_fallbacks!(fallbacks) when is_list(fallbacks) do
    if Enum.all?(fallbacks, &address?/1),
      do: :ok,
      else: raise(ArgumentError, "invalid :fallbacks: expected a list of {host, port}")
  end

  defp validate_fallbacks!(_other),
    do: raise(ArgumentError, "invalid :fallbacks: expected a list of {host, port}")

  defp address?({_host, port}), do: is_integer(port) and port in 1..65_535
  defp address?(_other), do: false

  defp validate_proxy!(nil), do: :ok

  defp validate_proxy!({:socks5, _host, port, opts}) when is_list(opts) do
    :ok = validate_port!(port)

    case {Keyword.get(opts, :username), Keyword.get(opts, :password)} do
      {nil, nil} ->
        :ok

      {user, pass} when is_binary(user) and is_binary(pass) ->
        Socks5.validate_auth!(user, pass)

      _partial ->
        raise ArgumentError, "invalid :proxy: give SOCKS5 :username and :password together"
    end
  end

  defp validate_proxy!({:mtproxy, _host, port, secret}) do
    :ok = validate_port!(port)

    case secret do
      <<_secret::binary-16>> -> :ok
      <<0xDD, _secret::binary-16>> -> :ok
      <<0xEE, _secret::binary-16, domain::binary>> -> valid_domain!(domain)
      _other -> raise ArgumentError, "invalid :proxy: " <> secret_error()
    end
  end

  defp validate_proxy!(_other) do
    raise ArgumentError,
          "invalid :proxy: expected {:socks5, host, port, opts} or {:mtproxy, host, port, secret}"
  end

  defp validate_port!(port) when is_integer(port) and port in 1..65_535, do: :ok
  defp validate_port!(_port), do: raise(ArgumentError, "invalid :proxy: bad port")

  defp valid_domain!(domain) do
    if FakeTls.valid_domain?(domain),
      do: :ok,
      else: raise(ArgumentError, "invalid :proxy: " <> secret_error())
  end

  defp secret_error,
    do:
      "an MTProxy secret is 16 bytes, 17 starting with 0xdd, or 0xee, 16 bytes and a domain " <>
        "(1-182 bytes of a host name)"

  @doc """
  Connects to DC `host`:`port` as `opts` say, sends the transport's opening bytes, and returns
  the socket (with `socket_options` applied, `active` included) and the transport state.
  """
  @spec connect(
          :inet.socket_address() | :inet.hostname(),
          :inet.port_number(),
          [option()],
          [:gen_tcp.connect_option()],
          timeout()
        ) :: {:ok, :gen_tcp.socket(), t()} | {:error, term()}
  def connect(host, port, opts, socket_options, timeout) do
    proxy = Keyword.get(opts, :proxy)

    with {:ok, socket} <- open(proxy, {host, port}, socket_options, timeout) do
      {opening, transport} = start(proxy, opts)

      case :gen_tcp.send(socket, opening) do
        :ok ->
          {:ok, socket, transport}

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, reason}
      end
    end
  end

  defp open(nil, {host, port}, socket_options, timeout),
    do: :gen_tcp.connect(host, port, socket_options, timeout)

  defp open(
         {:mtproxy, host, port, <<0xEE, secret::binary-16, domain::binary>>},
         _dc,
         options,
         timeout
       ),
       do: FakeTls.connect(host, port, {secret, domain}, options, timeout)

  defp open({:mtproxy, proxy_host, proxy_port, _secret}, _dc, socket_options, timeout),
    do: :gen_tcp.connect(proxy_host, proxy_port, socket_options, timeout)

  defp open({:socks5, _host, _port, _opts} = proxy, target, socket_options, timeout),
    do: Socks5.connect(proxy, target, socket_options, timeout)

  @doc """
  The opening bytes and the transport state for `proxy` and `opts` (see `connect/5`, which
  sends them).
  """
  @spec start(proxy() | nil, [option()]) :: {iodata(), t()}
  # After the handshake: a ChangeCipherSpec, then the obfuscation header in a record of its own.
  def start({:mtproxy, _host, _port, <<0xEE, secret::binary-16, _domain::binary>>}, opts) do
    {opening, transport} = obfuscated(:padded, @padded_tag, opts, secret)
    {[FakeTls.change_cipher_spec() | FakeTls.wrap([opening])], %{transport | tls: <<>>}}
  end

  def start({:mtproxy, _host, _port, <<0xDD, secret::binary-16>>}, opts),
    do: obfuscated(:padded, @padded_tag, opts, secret)

  def start({:mtproxy, _host, _port, <<secret::binary-16>>}, opts),
    do: obfuscated(:intermediate, @intermediate_tag, opts, secret)

  def start(_direct_or_socks5, opts) do
    if Keyword.get(opts, :obfuscated, false),
      do: obfuscated(:intermediate, @intermediate_tag, opts, nil),
      else: {Intermediate.tag(), %__MODULE__{}}
  end

  defp obfuscated(codec, tag, opts, secret) do
    {opening, streams} = Obfuscated.start(tag, header_dc(opts), secret)
    {opening, %__MODULE__{codec: codec, encrypt: streams.encrypt, decrypt: streams.decrypt}}
  end

  @doc """
  The DC id an obfuscated header carries: `+10000` on the test servers, negative for a media
  DC.

      iex> Telixir.MTProto.Transport.header_dc(dc: 2)
      2
      iex> Telixir.MTProto.Transport.header_dc(dc: 2, test: true)
      10002
      iex> Telixir.MTProto.Transport.header_dc(dc: 4, media: true)
      -4
  """
  @spec header_dc([option()]) :: integer()
  def header_dc(opts) do
    dc = Keyword.get(opts, :dc) || 0
    in_mode = if Keyword.get(opts, :test, false), do: dc + 10_000, else: dc
    if Keyword.get(opts, :media, false), do: -in_mode, else: in_mode
  end

  @doc """
  Frames one packet for the wire: its length (and, padded, 0-3 random bytes), encrypted when
  obfuscated.
  """
  @spec frame(t(), iodata()) :: nonempty_list(iodata())
  def frame(%__MODULE__{codec: :intermediate, encrypt: nil}, packet),
    do: Intermediate.frame(packet)

  def frame(%__MODULE__{codec: :intermediate, encrypt: stream}, packet),
    do: encrypt(stream, Intermediate.frame(packet))

  def frame(%__MODULE__{codec: :padded, encrypt: stream, tls: nil}, packet) do
    padding = binary_part(padding(), 0, :rand.uniform(4) - 1)
    encrypt(stream, Intermediate.frame([packet, padding]))
  end

  def frame(%__MODULE__{tls: _buffer} = transport, packet) do
    encrypted = frame(%{transport | tls: nil}, packet)
    FakeTls.wrap(encrypted)
  end

  # The padding's length is what hides the packet's; its bytes are encrypted by the stream
  # like the rest, so they're drawn once per VM, from the strong source, and sliced. A draw
  # per packet cost 0.34 us of the 0.85 us a padded frame takes (bench/transport.exs).
  defp padding do
    case :persistent_term.get({__MODULE__, :padding}, nil) do
      nil -> draw_padding()
      bytes -> bytes
    end
  end

  defp draw_padding do
    bytes = :crypto.strong_rand_bytes(3)
    :ok = :persistent_term.put({__MODULE__, :padding}, bytes)
    bytes
  end

  # The stream takes the frame in batches of about @batch bytes, in order (CTR output doesn't
  # depend on how the input is cut). One call on the whole frame would first join it into one
  # binary: a 512 KiB upload part costs 4 times as much that way (bench/transport.exs).
  defp encrypt(stream, frame) do
    frame
    |> List.flatten()
    |> batches(0, [], [])
    |> Enum.map(&:crypto.crypto_update(stream, &1))
  end

  defp batches([], _size, [], done), do: :lists.reverse(done)
  defp batches([], _size, batch, done), do: :lists.reverse([:lists.reverse(batch) | done])

  defp batches(parts, size, batch, done) when size >= @batch,
    do: batches(parts, 0, [], [:lists.reverse(batch) | done])

  defp batches([part | rest], size, batch, done),
    do: batches(rest, size + part_size(part), [part | batch], done)

  defp part_size(part) when is_binary(part), do: byte_size(part)
  defp part_size(_byte), do: 1

  @doc """
  Received bytes (as they come, in order) as the inner transport's: decrypted when obfuscated,
  out of their TLS records with fake-TLS (a record not yet whole waits in the returned
  state). Plain bytes pass through.
  """
  @spec receive(t(), binary()) :: {:ok, binary(), t()} | {:error, :tls_record}
  def receive(%__MODULE__{decrypt: nil} = transport, bytes), do: {:ok, bytes, transport}

  def receive(%__MODULE__{decrypt: stream, tls: nil} = transport, bytes),
    do: {:ok, :crypto.crypto_update(stream, bytes), transport}

  # Each record decrypted alone, then joined once (cheaper than joining, then decrypting).
  def receive(%__MODULE__{decrypt: stream, tls: buffer} = transport, bytes) do
    with {:ok, payloads, rest} <- FakeTls.unwrap(bytes, buffer) do
      plain = for payload <- payloads, do: :crypto.crypto_update(stream, payload)
      {:ok, IO.iodata_to_binary(plain), %{transport | tls: rest}}
    end
  end

  @doc """
  Takes the padding off the packets of a padded stream; others are returned as they are. A
  packet's own structure says where it ends: an encrypted message is its 24-byte header plus
  whole 16-byte blocks, a plain one says its length, and a short negative number is a
  transport error.

      iex> transport = %Telixir.MTProto.Transport{codec: :padded}
      iex> Telixir.MTProto.Transport.unpad(transport, [<<-404::little-32, 9, 9>>])
      [{:transport_error, -404}]
      iex> [packet] = Telixir.MTProto.Transport.unpad(transport, [<<1::64, 0::128, 0::128, 7, 7, 7>>])
      iex> byte_size(packet)
      40
  """
  @spec unpad(t(), [Intermediate.packet()]) :: [Intermediate.packet()]
  def unpad(%__MODULE__{codec: :padded}, packets), do: Enum.map(packets, &unpad_packet/1)
  def unpad(%__MODULE__{}, packets), do: packets

  defp unpad_packet({:transport_error, _code} = error), do: error

  defp unpad_packet(<<code::little-signed-32, _padding::binary>> = packet)
       when code < 0 and byte_size(packet) < 24,
       do: {:transport_error, code}

  defp unpad_packet(<<0::64, _msg_id::64, length::little-32, _rest::binary>> = packet)
       when byte_size(packet) >= 20 + length,
       do: binary_part(packet, 0, 20 + length)

  defp unpad_packet(packet) when byte_size(packet) >= 24 do
    blocks = div(byte_size(packet) - 24, 16)
    binary_part(packet, 0, 24 + blocks * 16)
  end

  defp unpad_packet(packet), do: packet
end
