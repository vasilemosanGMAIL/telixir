defmodule Telixir.MTProto.Session do
  # The state machine: each kind of event goes to the module that handles it.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  One MTProto session with one DC, as a `:gen_statem`: it connects, creates an auth key when
  it has none, encrypts requests, matches results to callers, acks what the server sends,
  follows salt and clock corrections, switches to each new server salt before the old one
  runs out (`Telixir.MTProto.Session.Salts`), keeps the connection alive, and reconnects (resending
  unanswered requests) when the connection drops.

      {:ok, session} = Telixir.MTProto.Session.start_link(host: {149, 154, 167, 40}, dc: 2, test: true)
      {:ok, config} = Telixir.MTProto.Session.invoke(session, request)

  States: `:disconnected` (connecting, with backoff), `:handshake` (creating the auth key over
  the same connection) and `:connected`. Calls made while not connected wait for the
  connection.

  Results travel back to the caller as raw bytes and are decoded in the caller's process
  (`invoke/3`), so decoding big answers doesn't hold up the session.

  The owner (the process that started the session, or `:owner`) receives:

    * `{:telixir_mtproto, session, {:auth_key, result}}` - a new auth key; store it (it's a secret)
      and pass it as `:auth_key` next time
    * `{:telixir_mtproto, session, {:update, body}}` - a message that isn't an answer (raw TL bytes)
    * `{:telixir_mtproto, session, :new_session}` - the server created a new session; updates may
      have been missed in between
    * `{:telixir_mtproto, session, {:disconnected, reason}}`
    * `{:telixir_mtproto, session, {:auth_key_unknown, key_id, streak}}` - with `unknown_key: :ask`,
      the server said it doesn't know the auth key `key_id` (transport error `-404`), for the
      `streak`-th time with no message decrypted in between. The session keeps the key and
      reconnects, with a backoff that grows until a message decrypts again; call
      `forget_key/2` to make a new key instead.
  """

  @behaviour :gen_statem

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Handshake
  alias Telixir.MTProto.Redact
  alias Telixir.MTProto.Session.Codec
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Outbox
  alias Telixir.MTProto.Session.Pending
  alias Telixir.MTProto.Session.Receiver
  alias Telixir.MTProto.Session.Recovery
  alias Telixir.MTProto.Transport

  @default_timeout 30_000

  @typedoc """
  Options:

    * `:host` - DC address (required); `:port` (default 443)
    * `:dc`, `:test`, `:media`, `:rsa_keys` - for the auth key exchange (see
      `Telixir.MTProto.Handshake`)
    * `:auth_key` - a `Telixir.MTProto.Handshake.result()` from an earlier session
    * `:owner` - the process that receives events (default: the caller)
    * `:max_pending` - maximum queued and in-flight calls (default 1024)
    * `:handshake_timeout` - how long the auth key exchange may take before the session
      reconnects, in ms (default 15 s: three round trips and a factorisation of about 10 ms)
    * `:send_timeout` - how long a send may wait for the socket, earlier sends included,
      before the connection is closed and made again, in ms (default 60 s)
    * `:keepalive` - the interval of keepalive pings, in ms (default 60 s). A connection where
      nothing arrives between two pings (not even the first one's pong) is taken as dead.
      At most 70 s (the server closes a connection that sends no ping for 75 s), and well
      above the round trip
    * `:unknown_key` - what a `-404` transport error (the server doesn't know the auth key)
      does: `:forget` (default) makes a new key on the next connection; `:ask` keeps it and
      tells the owner, who calls `forget_key/1` if it wants a new one. A transport error isn't
      authenticated, so anyone on the path can send one: an owner whose key is logged in
      should keep it rather than lose the login to a forged packet
    * `:forget_interval` - with `unknown_key: :forget`, the least time between two new keys,
      in ms (default 5 minutes): a `-404` sooner than that after the last one that made a key
      only reconnects, so a forged `-404` on every connection can't make a key each time
    * `:name` - registers the process (an atom, or a `:gen_statem` server name)
    * `:fallbacks` - other `{host, port}` addresses of the same DC. When connecting fails, the
      next connection tries the next address, round the list; an address that connected is
      kept until it fails. `set_fallbacks/2` replaces them later
    * `:proxy`, `:obfuscated` - how to reach the DC: directly (default), obfuscated, through
      a SOCKS5 proxy or an MTProxy; see `Telixir.MTProto.Transport`. With an MTProxy, `:host` and
      `:port` are still the DC's (for the auth key exchange); the proxy's are in `:proxy`
  """
  @type option ::
          {:host, :inet.socket_address() | :inet.hostname()}
          | {:port, :inet.port_number()}
          | {:auth_key, Handshake.result()}
          | {:owner, pid()}
          | {:max_pending, pos_integer()}
          | {:unknown_key, :forget | :ask}
          | {:forget_interval, non_neg_integer()}
          | {:handshake_timeout, pos_integer()}
          | {:keepalive, pos_integer()}
          | {:send_timeout, pos_integer()}
          | {:name, atom() | :gen_statem.server_name()}
          | Transport.option()
          | Handshake.option()

  @doc "Starts a session linked to the caller."
  @spec start_link([option()]) :: :gen_statem.start_ret()
  def start_link(opts) do
    :ok = Pending.validate_limit(opts)
    :ok = Pending.validate_timing(opts)
    :ok = Transport.validate!(opts)
    init_opts = Keyword.put_new(opts, :owner, self())
    # Off-heap: a burst of incoming packets doesn't grow the heap the GC scans.
    # Hibernates a second after its last message. An idle account's session wakes once a
    # minute for its keepalive ping, which leaves it at about 12 KB instead of 2.4 KB until
    # it hibernates again (bench/account_memory.exs). A hibernation and the
    # wake-up after it cost about 9 µs.
    start_opts = [hibernate_after: 1_000, spawn_opt: [message_queue_data: :off_heap]]

    case Keyword.fetch(opts, :name) do
      {:ok, name} -> start_named(name, init_opts, start_opts)
      :error -> :gen_statem.start_link(__MODULE__, init_opts, start_opts)
    end
  end

  @doc false
  @spec child_spec([option()]) :: :supervisor.child_spec()
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Sends an encoded request and returns the raw result bytes (decode them with
  `Telixir.TL.Api.decode_result/2`). RPC errors come back as `{:rpc, code, message}`.
  Queued and in-flight calls expire with the caller's timeout; expiry prevents further sends
  but cannot cancel work already received by the server. A full queue returns `:overloaded`.
  """
  @spec call(:gen_statem.server_ref(), iodata(), timeout()) ::
          {:ok, binary()} | {:error, Error.t()}
  def call(session, body, timeout \\ @default_timeout),
    do: :gen_statem.call(session, {:request, body, :rpc, Pending.deadline(timeout)}, timeout)

  @doc """
  Encodes a `Telixir.TL.Api` request, sends it, and decodes the result in the caller.

  A field of the wrong type (a phone as an integer, say) is a programmer error: it raises
  `ArgumentError` naming the request and the encoder's exception, never the value, which may
  be a secret (`Telixir.MTProto.Session.Codec`).
  """
  @spec invoke(:gen_statem.server_ref(), Codec.request(), timeout()) ::
          {:ok, term()} | {:error, Error.t()}
  def invoke(session, request, timeout \\ @default_timeout) do
    body = Codec.encode!(request)

    with {:ok, bytes} <- call(session, body, timeout) do
      Codec.decode(request, bytes)
    end
  end

  @doc """
  Drops the auth key `key_id` (from `:auth_key_unknown`, with `unknown_key: :ask`): the next
  connection creates a new one. Ignored when the session no longer has that key (it made a
  new one already) or is creating one: a late call must not throw a fresh key away.
  """
  @spec forget_key(:gen_statem.server_ref(), <<_::64>>) :: :ok
  def forget_key(session, key_id), do: :gen_statem.cast(session, {:forget_key, key_id})

  @doc """
  Replaces the DC's other addresses (`:fallbacks`), for example once `help.getConfig` lists
  them. The current address stays; the new ones are tried when it fails.
  """
  @spec set_fallbacks(:gen_statem.server_ref(), [Transport.address()]) :: :ok
  def set_fallbacks(session, fallbacks) do
    :ok = Transport.validate!(fallbacks: fallbacks)
    :gen_statem.cast(session, {:fallbacks, fallbacks})
  end

  @doc "Pings the server and waits for the pong."
  @spec ping(:gen_statem.server_ref(), timeout()) :: :ok | {:error, Error.t()}
  def ping(session, timeout \\ @default_timeout),
    do:
      :gen_statem.call(
        session,
        {:request, Outbox.ping_body(), :ping, Pending.deadline(timeout)},
        timeout
      )

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(opts), do: {:ok, :disconnected, Data.new(opts)}

  # Keeps the auth key and request bodies (which can hold phone numbers) out of crash reports
  # and :sys.get_status.
  @impl :gen_statem
  def format_status(status) do
    redacted = Data.format_status(status)
    Redact.format_status(redacted)
  end

  # Raises again what an event raises, with no arguments in the stack trace
  # (Telixir.MTProto.Redact.reraise/3): they hold request bodies and decrypted messages.
  @impl :gen_statem
  def handle_event(type, event, state, data) do
    do_handle_event(type, event, state, data)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  # State enter calls can't send (a failed send would change state), so they schedule it.
  defp do_handle_event(:enter, _old, :disconnected, data), do: Outbox.disconnected(data)
  defp do_handle_event(:state_timeout, :connect, :disconnected, data), do: Outbox.connect(data)

  defp do_handle_event(:enter, _old, :handshake, _data),
    do: {:keep_state_and_data, [{:state_timeout, 0, :start}]}

  # The exchange runs before any key exists: a server that stops answering must not leave the
  # session waiting for ever.
  defp do_handle_event(:state_timeout, :start, :handshake, data) do
    {handshake, body} = Handshake.start(data.handshake_opts)

    case Outbox.send_plain(%{data | handshake: handshake}, body) do
      {:keep_state, sent} ->
        {:keep_state, sent, [{:state_timeout, elem(sent.timeouts, 0), :expired}]}

      disconnected ->
        disconnected
    end
  end

  defp do_handle_event(:state_timeout, :expired, :handshake, data),
    do: Outbox.reconnect(data, :handshake_timeout)

  defp do_handle_event(:enter, _old, :connected, data), do: Outbox.connected(data)

  defp do_handle_event(:state_timeout, {:resend, msg_ids}, :connected, data),
    do: Outbox.resend_all(data, msg_ids)

  defp do_handle_event({:timeout, :keepalive}, :ping, :connected, data),
    do: Outbox.send_keepalive(data)

  defp do_handle_event({:timeout, :ack}, :flush, :connected, data), do: Outbox.flush_acks(data)

  defp do_handle_event({:timeout, :answers}, :ask, :connected, data), do: Recovery.ask(data)

  # A new connection starts with none to ask for (Outbox.disconnected/1).
  defp do_handle_event({:timeout, :answers}, :ask, _state, _data), do: :keep_state_and_data

  defp do_handle_event({:timeout, :salts}, :fetch, :connected, data), do: Outbox.fetch_salts(data)

  # Not connected: entering :connected asks anyway.
  defp do_handle_event({:timeout, :salts}, :fetch, _state, _data), do: :keep_state_and_data

  # Telixir.MTProto.Session.Salts built the next step when the answer came.
  defp do_handle_event({:timeout, :salts}, {:switch, salt, next}, _state, data),
    do: {:keep_state, Data.put_salt(data, salt), [next]}

  defp do_handle_event({:call, from}, {:request, body, kind, deadline}, state, data) do
    case Pending.admit(data, from, body, kind, deadline) do
      {:ok, next, request} when state == :connected -> Outbox.submit(next, request)
      {:ok, next, request} -> {:keep_state, Pending.queue(next, request)}
      {:error, error} -> {:keep_state_and_data, [{:reply, from, {:error, error}}]}
    end
  end

  defp do_handle_event(:cast, {:forget_key, id}, :disconnected, %{auth_key: %{id: id}} = data),
    do: {:keep_state, %{data | auth_key: nil, salt: nil}}

  defp do_handle_event(:cast, {:forget_key, id}, :connected, %{auth_key: %{id: id}} = data),
    do: Outbox.reconnect(%{data | auth_key: nil, salt: nil}, {:transport, -404})

  defp do_handle_event(:cast, {:forget_key, _other}, _state, _data), do: :keep_state_and_data

  defp do_handle_event(:cast, {:fallbacks, fallbacks}, _state, data),
    do: {:keep_state, Data.set_fallbacks(data, fallbacks)}

  defp do_handle_event(:info, :flush_requests, :connected, data), do: Outbox.flush(data)

  # Disconnected meanwhile: what waits is sent once connected again.
  defp do_handle_event(:info, :flush_requests, _state, _data), do: :keep_state_and_data

  defp do_handle_event(:info, {:request_expired, ref}, _state, data),
    do: {:keep_state, Pending.cancel(data, ref)}

  defp do_handle_event(:info, {:DOWN, ref, :process, _pid, _reason}, _state, data),
    do: {:keep_state, Pending.cancel(data, ref)}

  defp do_handle_event(:info, {:tcp, socket, bytes}, state, %{socket: socket} = data) do
    :ok = :inet.setopts(socket, active: :once)
    Receiver.bytes(bytes, state, Outbox.heard(data))
  end

  defp do_handle_event(:info, {:tcp_closed, socket}, _state, %{socket: socket} = data),
    do: Outbox.reconnect(data, {:socket, :closed})

  defp do_handle_event(:info, {:tcp_error, socket, reason}, _state, %{socket: socket} = data),
    do: Outbox.reconnect(data, {:socket, reason})

  defp do_handle_event(_type, _event, _state, _data), do: :keep_state_and_data

  defp start_named(name, init_opts, start_opts) when is_atom(name),
    do: start_named({:local, name}, init_opts, start_opts)

  defp start_named(name, init_opts, start_opts),
    do: :gen_statem.start_link(name, __MODULE__, init_opts, start_opts)
end
