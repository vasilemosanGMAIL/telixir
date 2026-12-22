defmodule Telixir.MTProto.Session.Outbox do
  @moduledoc """
  The sending side of `Telixir.MTProto.Session`: connecting, requests, resends, acks, keepalive pings
  and reconnects. Every function returns a `:gen_statem` callback result.

  ## Containers

  Requests that arrive together go out together: a small request (a body up to 16 KiB) waits
  in the queue, and the first one sends the session a `:flush_requests` message. That message
  is handled after every call already in the mailbox, so the requests that came meanwhile
  are sent in one `msg_container` (up to 64 and 256 KiB a container, with the queued acks): one
  encryption, three SHA-256s and one `gen_tcp.send` instead of one each. A request alone goes
  out as itself, one message later than before; a large one (an upload part) goes at once.

  Each request in a container keeps its own message id, so its answer is matched as before.
  If the server rejects the container as a whole (`bad_server_salt` or `bad_msg_notification`
  naming the container's id), its requests are resent (`resend/2`); a fatal
  `bad_msg_notification` fails each of them (`Telixir.MTProto.Session.Inbox`).

  A request the server asks for again (`msg_resend_req`) keeps its message id, so the server
  can't run it twice (`Telixir.MTProto.Session.Recovery`). The spec allows an old id only inside a container.
  """

  alias Telixir.MTProto.MsgId
  alias Telixir.MTProto.PlainMessage
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Pending
  alias Telixir.MTProto.Transport
  alias Telixir.TL.MTProto

  @socket_options [:binary, packet: :raw, active: :once, nodelay: true]
  # Bodies up to this size wait to share a container; the spec allows 1,020 messages and
  # about 1 MB in one.
  @batch_body 16_384
  @batch_max 64
  # Bodies in one container, at most: well under the server's limit of about 1 MB.
  @batch_bytes 262_144
  @connect_timeout 10_000
  @max_backoff 30_000
  # The server drops the connection if no further ping arrives within this many seconds.
  @disconnect_delay 75

  @typedoc "A `:gen_statem` callback result."
  @type result :: :gen_statem.event_handler_result(atom())

  @doc "Enters `:disconnected`: closes the socket and schedules a connect after the backoff."
  @spec disconnected(Data.t()) :: result()
  def disconnected(data) do
    if data.socket, do: :gen_tcp.close(data.socket)
    delay = backoff(data.retries)

    {:keep_state,
     %{
       data
       | socket: nil,
         transport: nil,
         buffer: <<>>,
         ack_scheduled: false,
         pinged?: false,
         # The requests they answer are sent again on the next connection.
         wanted: %{}
     }, [{{:timeout, :ack}, :cancel}, {:state_timeout, delay, :connect}]}
  end

  @doc """
  Connects (directly or through a proxy, `Telixir.MTProto.Transport`), sends the transport's opening
  bytes, and moves on to `:handshake` or `:connected`.
  """
  @spec connect(Data.t()) :: result()
  def connect(data) do
    # send_timeout: a peer that stops reading must not block the session in gen_tcp.send. It
    # waits for earlier sends to drain too, so it's long: four 512 KiB upload parts take a
    # minute at 280 kbit/s. A dead connection is found by the keepalive.
    options = [send_timeout: elem(data.timeouts, 1), send_timeout_close: true] ++ @socket_options

    case Transport.connect(data.host, data.port, data.transport_opts, options, @connect_timeout) do
      {:ok, socket, transport} ->
        next = if data.auth_key, do: :connected, else: :handshake
        {:next_state, next, %{data | socket: socket, transport: transport}}

      {:error, reason} ->
        # Already :disconnected: repeat the state so its enter callback schedules the retry
        # (a plain transition to the same state would not, and the session would stall).
        {:next_state, :disconnected, data} = reconnect(next_address(data), {:socket, reason})
        {:repeat_state, data}
    end
  end

  # The address that failed goes to the back of the list (round robin over the DC's addresses).
  defp next_address(%{fallbacks: []} = data), do: data

  defp next_address(%{fallbacks: [{host, port} | rest]} = data),
    do: %{data | host: host, port: port, fallbacks: :lists.append(rest, [{data.host, data.port}])}

  @doc """
  Takes an admitted request while connected: a small one waits for the next flush, to share
  a container with those that arrive meanwhile; a large one is sent at once (see above).
  """
  @spec submit(Data.t(), Data.request()) :: result()
  def submit(data, request) do
    cond do
      :erlang.iolist_size(request.body) > @batch_body -> request(data, request)
      map_size(data.queued) + 1 >= @batch_max -> flush(Pending.queue(data, request))
      # Connected, the queue holds only what waits for a flush already on its way.
      map_size(data.queued) > 0 -> {:keep_state, Pending.queue(data, request)}
      true -> schedule_flush(Pending.queue(data, request))
    end
  end

  defp schedule_flush(data) do
    send(self(), :flush_requests)
    {:keep_state, data}
  end

  @doc """
  Sends the queued requests, in arrival order: in containers of up to 64 (and 256 KiB of
  bodies), or alone when only one is left or a body is large (queued while disconnected, an
  upload part). Expired ones are dropped.
  """
  @spec flush(Data.t()) :: result()
  def flush(data) do
    {live, rest} =
      data
      |> Pending.queued_requests()
      |> Enum.reduce({[], data}, fn {ref, request}, {acc, next} ->
        taken = Data.dequeue(next, ref)

        if Pending.expired?(request.deadline),
          do: {acc, Pending.discard(taken, request)},
          else: {[request | acc], taken}
      end)

    live
    |> :lists.reverse()
    |> batches()
    |> send_batches({:keep_state, rest})
  end

  @doc """
  Splits requests into those that share a container, in arrival order: a large body goes
  alone, the small ones between share containers.
  """
  @spec batches([Data.request()]) :: [[Data.request(), ...]]
  def batches(requests) do
    {done, current, _count, _bytes} = Enum.reduce(requests, {[], [], 0, 0}, &add_batch/2)
    batches = close_batch(done, current)
    :lists.reverse(batches)
  end

  defp add_batch(request, {done, current, count, bytes}) do
    size = :erlang.iolist_size(request.body)

    cond do
      size > @batch_body -> {[[request] | close_batch(done, current)], [], 0, 0}
      count == @batch_max -> {close_batch(done, current), [request], 1, size}
      bytes + size > @batch_bytes -> {close_batch(done, current), [request], 1, size}
      true -> {done, [request | current], count + 1, bytes + size}
    end
  end

  defp close_batch(done, []), do: done
  defp close_batch(done, current), do: [:lists.reverse(current) | done]

  defp send_batches([], result), do: result

  defp send_batches([batch | later], {:keep_state, data}),
    do: send_batches(later, send_batch(data, batch))

  # Disconnected: what wasn't sent waits in the queue again.
  defp send_batches(later, {:next_state, state, data}) do
    queued =
      for batch <- later, request <- batch, reduce: data, do: (acc -> Pending.queue(acc, request))

    {:next_state, state, queued}
  end

  defp send_batch(data, [request]), do: request(data, request)

  defp send_batch(data, requests) do
    {numbered, inner} = number_all(data, requests)
    send_container(numbered, inner)
  end

  @doc "Sends numbered requests, newest first, in one container, with the queued acks."
  @spec send_container(Data.t(), [{integer(), non_neg_integer(), Data.request()}, ...]) ::
          result()
  def send_container(data, inner) do
    {with_acks, acks} = container_acks(data)
    {next, container_id, seq_no} = Data.number(with_acks, false)
    body = Service.container(messages(inner) ++ acks)
    packet = Data.seal(next, container_id, seq_no, body)

    tracked =
      Enum.reduce(inner, next, fn {msg_id, seq_no, request}, acc ->
        Data.track(acc, msg_id, %{request | container: container_id, seq_no: seq_no})
      end)

    send_packet(tracked, packet)
  end

  # Each request's own message id and seq_no inside the container, newest first.
  defp number_all(data, requests) do
    Enum.reduce(requests, {data, []}, fn request, {acc, numbered} ->
      {next, msg_id, seq_no} = Data.number(acc, true)
      {next, [{msg_id, seq_no, request} | numbered]}
    end)
  end

  defp messages(numbered) do
    for {msg_id, seq_no, request} <- :lists.reverse(numbered),
        do: %{msg_id: msg_id, seq_no: seq_no, body: request.body}
  end

  # The acks waiting for their timer go in the container too.
  defp container_acks(%{acks: []} = data), do: {data, []}

  defp container_acks(data) do
    {acks, taken} = Data.take_acks(data)
    {next, msg_id, seq_no} = Data.number(taken, false)
    {next, [%{msg_id: msg_id, seq_no: seq_no, body: Service.ack(acks)}]}
  end

  @doc "Sends an admitted request alone, retaining its original deadline across resends."
  @spec request(Data.t(), Data.request()) :: result()
  def request(data, request) do
    if Pending.expired?(request.deadline) do
      {:keep_state, Pending.discard(data, request)}
    else
      {next, msg_id, seq_no} = Data.number(data, true)
      packet = Data.seal(next, msg_id, seq_no, request.body)
      tracked = Data.track(next, msg_id, %{request | container: nil, seq_no: seq_no})
      send_packet(tracked, packet)
    end
  end

  @doc """
  Sends a pending request again, under a new message id. When `msg_id` is a container's, its
  requests still pending are sent again, each alone.
  """
  @spec resend(Data.t(), integer()) :: result()
  def resend(data, msg_id) do
    case Data.pop(data, msg_id) do
      {nil, next} -> resend_container(next, msg_id)
      {request, next} -> request(next, request)
    end
  end

  # Rare (a container the server rejected), so a scan of the pending requests.
  defp resend_container(data, container_id) do
    data.pending
    |> Enum.flat_map(fn
      {msg_id, %{container: ^container_id}} -> [msg_id]
      _other -> []
    end)
    |> Enum.sort()
    |> Enum.reduce_while({:keep_state, data}, &resend_step/2)
  end

  @doc """
  Enters `:connected`: schedules the resend of what was pending when the connection came back,
  the keepalive, and a request for the salts to come (`Telixir.MTProto.Session.Salts`) one keepalive
  interval later, which replaces the plan from the last connection. Not at once: a
  connection's first messages are the ones waiting, and the salt it has is good for a while.

  Only previously sent requests are resent. Queued calls are then drained in arrival order;
  requests admitted after connection are sent immediately and must not go out twice.
  """
  @spec connected(Data.t()) :: result()
  def connected(data) do
    unanswered = Pending.pending_ids(data)

    # The backoff starts over once a message decrypts (Data.alive/1), not here: a connection
    # that's refused right after connecting (a -404) must not retry every second.
    {next, ack_timer} = Data.schedule_acks(data)

    {:keep_state, next,
     [
       {:state_timeout, 0, {:resend, unanswered}},
       # Telixir.MTProto.Session.Salts.fetch/1, built here (one dependency fewer).
       {{:timeout, :salts}, next.keepalive, :fetch} | keepalive(next) ++ ack_timer
     ]}
  end

  @doc "Sends the given pending requests again, in order (after a reconnect)."
  @spec resend_all(Data.t(), [integer()]) :: result()
  def resend_all(data, msg_ids) do
    case Enum.reduce_while(msg_ids, {:keep_state, data}, &resend_step/2) do
      {:keep_state, next} -> flush(next)
      disconnected -> disconnected
    end
  end

  @doc "Sends the queued acks."
  @spec flush_acks(Data.t()) :: result()
  def flush_acks(%{acks: []}), do: :keep_state_and_data

  def flush_acks(data) do
    {acks, taken} = Data.take_acks(data)
    send_service(taken, Service.ack(acks), false)
  end

  @doc "Encrypts and sends one service message that nothing waits for."
  @spec send_service(Data.t(), iodata(), boolean()) :: result()
  def send_service(data, body, content_related?) do
    {next, _msg_id, packet} = Data.encrypt(data, body, content_related?)
    send_packet(next, packet)
  end

  @doc "The ping body: `ping_delay_disconnect`, so a dead client's connection gets closed."
  @spec ping_body() :: nonempty_list(iodata())
  def ping_body do
    ping = %{_: :ping_delay_disconnect, ping_id: 0, disconnect_delay: @disconnect_delay}
    MTProto.encode(ping)
  end

  @doc "The timer action for the next keepalive ping."
  @spec keepalive(Data.t()) :: [:gen_statem.action()]
  def keepalive(data), do: [{{:timeout, :keepalive}, data.keepalive, :ping}]

  @doc """
  Sends a keepalive ping and schedules the next. If nothing at all arrived since the previous
  ping (not even its pong), the connection is dead without having closed (a half-open TCP
  connection): it reconnects instead.

  Liveness costs no timer per packet: receiving clears `pinged?` (`heard/1`), and each
  keepalive tick checks it.
  """
  @spec send_keepalive(Data.t()) :: result()
  def send_keepalive(%{pinged?: true} = data), do: reconnect(data, {:socket, :timeout})

  def send_keepalive(data) do
    {next, _msg_id, packet} = Data.encrypt(data, ping_body(), true)

    case send_packet(next, packet) do
      {:keep_state, sent} -> {:keep_state, %{sent | pinged?: true}, keepalive(sent)}
      disconnected -> disconnected
    end
  end

  @doc """
  Asks for the salts to come. Nothing waits for the answer: it comes as `future_salts`
  (`Telixir.MTProto.Session.Inbox`), and a lost one is asked for again on the next connection.
  """
  @spec fetch_salts(Data.t()) :: result()
  def fetch_salts(data), do: send_service(data, Service.future_salts(), true)

  @doc "Notes that something arrived since the last keepalive ping."
  @spec heard(Data.t()) :: Data.t()
  def heard(%{pinged?: true} = data), do: %{data | pinged?: false}
  def heard(data), do: data

  @doc "Sends an unencrypted body (auth key exchange)."
  @spec send_plain(Data.t(), iodata()) :: result()
  def send_plain(data, body) do
    msg_id = MsgId.next(data.last_msg_id, 0)
    send_packet(%{data | last_msg_id: msg_id}, PlainMessage.wrap(msg_id, body))
  end

  @doc "Frames and writes one packet."
  @spec send_packet(Data.t(), iodata()) :: result()
  def send_packet(data, packet) do
    case :gen_tcp.send(data.socket, Transport.frame(data.transport, packet)) do
      :ok -> {:keep_state, data}
      {:error, reason} -> reconnect(data, {:socket, reason})
    end
  end

  @doc "Tells the owner and goes to `:disconnected` (pending requests are kept)."
  @spec reconnect(Data.t(), Telixir.MTProto.Error.reason()) :: result()
  def reconnect(data, reason) do
    notify(data, {:disconnected, reason})
    {:next_state, :disconnected, %{data | retries: data.retries + 1, handshake: nil}}
  end

  @doc "Sends an event to the owner."
  @spec notify(Data.t(), term()) :: term()
  def notify(data, event), do: send(data.owner, {:telixir_mtproto, self(), event})

  defp resend_step(msg_id, {:keep_state, data}) do
    case resend(data, msg_id) do
      {:keep_state, next} -> {:cont, {:keep_state, next}}
      disconnected -> {:halt, disconnected}
    end
  end

  defp backoff(0), do: 0
  defp backoff(retries), do: min(@max_backoff, 500 * Bitwise.bsl(1, min(retries, 6)))
end
