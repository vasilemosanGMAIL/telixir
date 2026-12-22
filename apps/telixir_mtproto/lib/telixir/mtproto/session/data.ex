defmodule Telixir.MTProto.Session.Data do
  @moduledoc """
  State of an `Telixir.MTProto.Session` and its bookkeeping: message ids, sequence numbers,
  encryption of outgoing messages, pending requests, pending acks and the server message ids
  already handled (`Telixir.MTProto.Session.Seen`).

  Holds the auth key: `inspect/1` shows only non-secret fields.
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.MsgId

  @derive {Inspect, only: [:host, :port, :seq, :time_offset]}
  defstruct [
    :owner,
    :host,
    :port,
    :handshake_opts,
    :socket,
    :transport,
    :auth_key,
    :salt,
    :session_id,
    :handshake,
    :seen,
    buffer: <<>>,
    transport_opts: [],
    fallbacks: [],
    time_offset: 0,
    last_msg_id: 0,
    seq: 0,
    pending: %{},
    queued: %{},
    callers: %{},
    max_pending: 1024,
    unknown_key: {:forget, 300_000, nil},
    wanted: %{},
    timeouts: {15_000, 60_000},
    pinged?: false,
    keepalive: 60_000,
    unknown_key_streak: 0,
    acks: [],
    ack_count: 0,
    ack_scheduled: false,
    retries: 0
  ]

  @typedoc "What a pending request is waiting for."
  @type request :: %{
          from: :gen_statem.from(),
          body: iodata(),
          kind: :rpc | :ping,
          deadline: integer() | :infinity,
          monitor: reference(),
          timer: reference() | nil,
          order: integer(),
          # The container it last went in, if it went in one (`Telixir.MTProto.Session.Outbox`).
          container: integer() | nil,
          # Its own number, for a repeat under the same id (`Telixir.MTProto.Session.Recovery`).
          seq_no: non_neg_integer() | nil
        }

  @type t :: %__MODULE__{
          owner: pid(),
          host: :inet.socket_address() | :inet.hostname(),
          port: :inet.port_number(),
          handshake_opts: keyword(),
          socket: :gen_tcp.socket() | nil,
          # The connection's framing and obfuscation (`Telixir.MTProto.Transport`); `nil` until
          # it's
          # open. Its options may hold a proxy's password or secret.
          transport: Telixir.MTProto.Transport.t() | nil,
          transport_opts: [Telixir.MTProto.Transport.option()],
          # The DC's other addresses, tried in turn when connecting fails.
          fallbacks: [Telixir.MTProto.Transport.address()],
          auth_key: AuthKey.t() | nil,
          salt: <<_::64>> | nil,
          session_id: <<_::64>>,
          handshake: Telixir.MTProto.Handshake.t() | nil,
          # Server message ids already handled (`Telixir.MTProto.Session.Seen`, its `t` type).
          seen: {pos_integer(), integer() | nil, integer(), [integer(), ...]} | nil,
          # The receive buffer of `Telixir.MTProto.Transport.Intermediate.feed/2` (its `buffer`
          # type).
          buffer: binary() | {:frame, pos_integer(), pos_integer(), [binary()]},
          time_offset: integer(),
          last_msg_id: non_neg_integer(),
          seq: non_neg_integer(),
          pending: %{integer() => request()},
          queued: %{reference() => request()},
          callers: %{reference() => integer() | :queued},
          max_pending: pos_integer(),
          # `{:forget, interval, last}`: a -404 makes a new key, at most one per `interval` ms;
          # `last` is when the last one did (monotonic ms). One field, not three: past 32 keys
          # a map is a hash map, slower to read and update.
          unknown_key: :ask | {:forget, non_neg_integer(), integer() | nil},
          # The server's messages to ask for (`Telixir.MTProto.Session.Answers`, its `t` type).
          wanted: %{integer() => {integer() | nil, non_neg_integer(), integer()}},
          # `{handshake, send}`, in ms.
          timeouts: {pos_integer(), pos_integer()},
          # A keepalive ping went out and nothing has arrived since.
          pinged?: boolean(),
          keepalive: pos_integer(),
          # -404s in a row with no message decrypted in between.
          unknown_key_streak: non_neg_integer(),
          ack_count: non_neg_integer(),
          ack_scheduled: boolean(),
          acks: [integer()],
          retries: non_neg_integer()
        }

  @doc "Redacts state and buffered events in OTP status and crash reports."
  @spec format_status(map()) :: map()
  def format_status(status) do
    status
    |> Map.update(:data, nil, &inspect/1)
    |> Map.update(:queue, [], &redact_events/1)
    |> Map.update(:postponed, [], &redact_events/1)
  end

  @doc """
  Notes that a message from the server decrypted: the connection works and the key is known,
  so the reconnect backoff and the run of `-404`s start over.
  """
  @spec alive(t()) :: t()
  def alive(%{retries: 0, unknown_key_streak: 0} = data), do: data
  def alive(data), do: %{data | retries: 0, unknown_key_streak: 0}

  @doc "Initial state from `Telixir.MTProto.Session.start_link/1` options."
  @spec new(keyword()) :: t()
  def new(opts) do
    key = Keyword.get(opts, :auth_key)

    %__MODULE__{
      owner: Keyword.fetch!(opts, :owner),
      max_pending: Keyword.get(opts, :max_pending, 1024),
      unknown_key: unknown_key(opts),
      timeouts:
        {Keyword.get(opts, :handshake_timeout, 15_000), Keyword.get(opts, :send_timeout, 60_000)},
      keepalive: Keyword.get(opts, :keepalive, 60_000),
      host: Keyword.fetch!(opts, :host),
      port: Keyword.get(opts, :port, 443),
      fallbacks: Keyword.get(opts, :fallbacks, []),
      handshake_opts: Keyword.take(opts, [:dc, :test, :media, :rsa_keys]),
      transport_opts: Keyword.take(opts, [:proxy, :obfuscated, :dc, :test, :media]),
      auth_key: key && key.auth_key,
      salt: key && key.server_salt,
      time_offset: (key && key.time_offset) || 0,
      session_id: :crypto.strong_rand_bytes(8)
    }
  end

  defp unknown_key(opts) do
    case Keyword.get(opts, :unknown_key, :forget) do
      :ask -> :ask
      :forget -> {:forget, Keyword.get(opts, :forget_interval, 300_000), nil}
    end
  end

  @doc """
  Numbers and encrypts one outgoing body. Content-related messages (requests) get odd
  `seq_no` values and advance the counter; others (acks) get even ones. Returns the new state,
  the message id and the packet.
  """
  @spec encrypt(t(), iodata(), boolean()) :: {t(), integer(), iodata()}
  def encrypt(%__MODULE__{} = data, body, content_related?) do
    {next, msg_id, seq_no} = number(data, content_related?)
    {next, msg_id, seal(next, msg_id, seq_no, body)}
  end

  @doc """
  The next message id and `seq_no`, for a message sent alone (`encrypt/3`) or inside a
  container. Returns the new state with them.
  """
  @spec number(t(), boolean()) :: {t(), integer(), non_neg_integer()}
  def number(%__MODULE__{} = data, content_related?) do
    msg_id = MsgId.next(data.last_msg_id, data.time_offset)
    {seq_no, seq} = seq_no(data.seq, content_related?)
    {%{data | last_msg_id: msg_id, seq: seq}, msg_id, seq_no}
  end

  @doc "Encrypts a numbered body into a packet."
  @spec seal(t(), integer(), non_neg_integer(), iodata()) :: [binary(), ...]
  def seal(%__MODULE__{} = data, msg_id, seq_no, body) do
    header = %{salt: data.salt, session_id: data.session_id, msg_id: msg_id, seq_no: seq_no}
    EncryptedMessage.encrypt(data.auth_key, header, body, :client)
  end

  @doc "Remembers a request until its answer arrives."
  @spec track(t(), integer(), request()) :: t()
  def track(data, msg_id, request) do
    %{
      data
      | pending: Map.put(data.pending, msg_id, request),
        callers: Map.put(data.callers, request.monitor, msg_id)
    }
  end

  @doc "Removes a pending request without releasing its lifetime tracking (for resends)."
  @spec pop(t(), integer()) :: {request() | nil, t()}
  def pop(data, msg_id) do
    {request, pending} = Map.pop(data.pending, msg_id)
    {request, %{data | pending: pending}}
  end

  @doc "Removes a queued request before sending it."
  @spec dequeue(t(), reference()) :: t()
  def dequeue(data, ref), do: %{data | queued: Map.delete(data.queued, ref)}

  @doc "Takes a pending request out by message id."
  @spec take(t(), integer()) :: {request() | nil, t()}
  def take(data, msg_id) do
    case Map.pop(data.pending, msg_id) do
      {nil, _pending} ->
        {nil, data}

      {request, pending} ->
        release_tracking(request)
        next = %{data | pending: pending, callers: Map.delete(data.callers, request.monitor)}
        {request, next}
    end
  end

  @doc "Queues an ack for a received message, if it's content-related."
  @spec ack_later(t(), integer(), non_neg_integer()) :: t()
  def ack_later(data, msg_id, seq_no) do
    if rem(seq_no, 2) == 1, do: queue_ack(data, msg_id), else: data
  end

  @doc "Queues one acknowledgement in constant time."
  @spec queue_ack(t(), integer()) :: t()
  def queue_ack(data, msg_id),
    do: %{data | acks: [msg_id | data.acks], ack_count: data.ack_count + 1}

  @doc "Starts the ack deadline once, until the batch is flushed."
  @spec schedule_acks(t()) :: {t(), [:gen_statem.action()]}
  def schedule_acks(%{ack_count: count, ack_scheduled: false} = data) when count > 0,
    do: {%{data | ack_scheduled: true}, [{{:timeout, :ack}, 500, :flush}]}

  def schedule_acks(data), do: {data, []}

  @doc "Releases a request's timer, monitor and index entry."
  @spec release(t(), request()) :: t()
  def release(data, request) do
    release_tracking(request)
    %{data | callers: Map.delete(data.callers, request.monitor)}
  end

  @doc "Removes and returns the queued acks."
  @spec take_acks(t()) :: {[integer()], t()}
  def take_acks(data),
    do: {:lists.reverse(data.acks), %{data | acks: [], ack_count: 0, ack_scheduled: false}}

  @doc "Sets the server salt from a `long` field."
  @spec put_salt(t(), integer()) :: t()
  def put_salt(data, salt), do: %{data | salt: <<salt::little-signed-64>>}

  @doc "Replaces the DC's other addresses; the current one is not among them."
  @spec set_fallbacks(t(), [Telixir.MTProto.Transport.address()]) ::
          t()
  def set_fallbacks(data, fallbacks),
    do: %{data | fallbacks: fallbacks -- [{data.host, data.port}]}

  @doc """
  Corrects the clock offset from a server message id (its high 32 bits are the server's Unix
  time), after a `bad_msg_notification` about our message ids.
  """
  @spec sync_clock(t(), integer(), integer()) :: t()
  def sync_clock(data, server_msg_id, now \\ System.os_time(:second)) do
    # The high 32 bits: msg ids are positive, so div is the shift.
    %{data | time_offset: div(server_msg_id, 0x1_0000_0000) - now}
  end

  defp release_tracking(request) do
    _remaining = if request.timer, do: Process.cancel_timer(request.timer)
    Process.demonitor(request.monitor, [:flush])
  end

  defp redact_events(events) when is_list(events), do: "#{length(events)} events (redacted)"
  defp redact_events(other), do: other

  defp seq_no(seq, true), do: {seq * 2 + 1, seq + 1}
  defp seq_no(seq, false), do: {seq * 2, seq}
end
