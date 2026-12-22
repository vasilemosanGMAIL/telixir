defmodule Telixir.MTProto.FakeDC do
  @moduledoc """
  A local TCP server that speaks MTProto to `Telixir.MTProto.Session` in tests.

  Unencrypted packets go to `Telixir.MTProto.FakeServer` (the auth key exchange). Encrypted ones are
  decrypted and passed to `respond`, a function of `(message, conn)` that returns a list of
  actions:

    * `{:send, body}` - an encrypted message from the server (content-related, odd seq_no)
    * `{:send_as, msg_id, body}` - the same with a message id of the test's choice (odd): a
      message the server announced, or sends again
    * `{:raw, bytes}` - bytes written as they are (for transport errors)
    * `:close` - close the connection

  `message` is the decrypted client message (`Telixir.MTProto.EncryptedMessage.t()`). `conn.calls`
  counts the client's messages on this DC so far, across connections. Each decrypted message
  is also sent to the test process as `{:fake_dc, message}`. A container's messages are
  handled one by one, each with a `container` key holding the container's message id.

  `push/2` sends a message without a request (an update), on the connection that sent the
  last encrypted message.

  `get_future_salts` is answered here, as the real server does, and not passed to `respond`
  or counted in `conn.calls`: by default with salts an hour long from now, or with what
  `put_future_salts/3` set. The test gets it as `{:fake_dc_salts, message}`, not
  `{:fake_dc, message}`. The answer isn't content-related (even seq_no), so the client sends
  no ack for it and the tests' messages stay as they were.
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.MsgId
  alias Telixir.MTProto.PlainMessage
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Transport.Intermediate
  alias Telixir.TL.Api
  alias Telixir.TL.MTProto

  @typedoc "A running fake DC."
  @type t :: %{port: :inet.port_number(), pid: pid(), counter: pid()}

  @doc "Starts a fake DC that knows `auth_key` (or none) and answers with `respond`."
  @spec start(AuthKey.t() | nil, (map(), map() -> list())) :: t()
  def start(auth_key, respond) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    {:ok, counter} =
      Agent.start_link(fn ->
        %{
          calls: 0,
          key: auth_key,
          server_msg_id: 0,
          last: nil,
          future_salts: nil,
          salt_answers: []
        }
      end)

    pid =
      spawn_link(fn -> accept(listener, %{test: test, respond: respond, counter: counter}) end)

    :ok = :gen_tcp.controlling_process(listener, pid)
    %{port: port, pid: pid, counter: counter}
  end

  @doc """
  Sends `body` (an update) on the connection that last asked for updates, as the real server
  does: the last one to send an API request, except a file request (`upload.*`) or one inside
  `invokeWithoutUpdates`. Acks, pings and other service messages don't count. Returns
  `{:error, :no_connection}` before any such request.
  """
  @spec push(t(), iodata()) :: :ok | {:error, term()}
  def push(%{counter: counter}, body) do
    case Agent.get(counter, & &1.last) do
      nil ->
        {:error, :no_connection}

      {socket, message} ->
        key = Agent.get(counter, & &1.key)
        ctx = %{counter: counter}
        header = %{salt: message.salt, session_id: message.session_id, seq_no: 1}

        packet =
          EncryptedMessage.encrypt(key, Map.put(header, :msg_id, next_msg_id(ctx)), body, :server)

        :gen_tcp.send(socket, frame(packet))
    end
  end

  @doc """
  Makes the next `get_future_salts` answers say the server's time is `now` (Unix seconds)
  and list `salts` (maps with `:valid_since`, `:valid_until`, `:salt`).
  """
  @spec put_future_salts(t(), integer(), [map()]) :: :ok
  def put_future_salts(%{counter: counter}, now, salts),
    do: Agent.update(counter, &%{&1 | future_salts: {now, salts}})

  @doc """
  Answers the next `get_future_salts` requests with `answers`, in order, before going back to
  the usual answer: `:ignore` (no answer at all), or `{:bad_salt, salt}` (a `bad_server_salt`
  naming `salt`).
  """
  @spec answer_salts(t(), [:ignore | {:bad_salt, integer()}]) :: :ok
  def answer_salts(%{counter: counter}, answers),
    do: Agent.update(counter, &%{&1 | salt_answers: answers})

  @doc "An `Telixir.MTProto.Handshake.result()` with a random key, for sessions that skip the exchange."
  @spec auth_result() :: Telixir.MTProto.Handshake.result()
  def auth_result do
    %{
      auth_key: random_key(),
      server_salt: <<1::64>>,
      time_offset: 0
    }
  end

  @doc "An `rpc_result` body answering message `req_msg_id`."
  @spec rpc_result(integer(), iodata()) :: iodata()
  def rpc_result(req_msg_id, result),
    do: [<<0xF35C6D01::little-32, req_msg_id::little-64>>, result]

  @doc "Encodes an `Telixir.TL.MTProto` or `Telixir.TL.Api` object."
  @spec encode(map()) :: binary()
  def encode(%{_: name} = object) do
    schema =
      if name in MTProto.__names__(), do: MTProto, else: Api

    object
    |> schema.encode()
    |> IO.iodata_to_binary()
  end

  @doc "Wraps bytes in `gzip_packed`."
  @spec gzip(iodata()) :: binary()
  def gzip(bytes) do
    packed = :zlib.gzip(bytes)
    encode(%{_: :gzip_packed, packed_data: packed})
  end

  @doc "A random auth key."
  @spec random_key() :: AuthKey.t()
  def random_key do
    256
    |> :crypto.strong_rand_bytes()
    |> AuthKey.new()
  end

  defp accept(listener, ctx) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        # Each connection is served on its own, so a second session to this DC (a media
        # session next to the main one) is answered while the first stays open.
        server = spawn_link(fn -> serve_new(socket, ctx) end)
        :ok = :gen_tcp.controlling_process(socket, server)
        send(server, :go)
        accept(listener, ctx)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve_new(socket, ctx) do
    receive do
      :go -> :ok
    end

    case :gen_tcp.recv(socket, 4, 5_000) do
      {:ok, <<0xEE, 0xEE, 0xEE, 0xEE>>} ->
        serve(socket, Map.put(ctx, :handshake, FakeServer.new()))

      _closed ->
        :ok
    end
  end

  defp serve(socket, ctx) do
    with {:ok, <<size::little-32>>} <- :gen_tcp.recv(socket, 4),
         {:ok, packet} <- :gen_tcp.recv(socket, size) do
      case handle(packet, socket, ctx) do
        {:continue, next} -> serve(socket, next)
        :closed -> :ok
      end
    else
      _closed -> :ok
    end
  end

  defp handle(<<0::64, _rest::binary>> = packet, socket, ctx) do
    {:ok, _msg_id, body} = PlainMessage.unwrap(packet)
    {server, answer} = FakeServer.answer(ctx.handshake, body)
    if server.auth_key, do: Agent.update(ctx.counter, &%{&1 | key: server.auth_key})
    :ok = :gen_tcp.send(socket, frame(PlainMessage.wrap(next_msg_id(ctx), answer)))
    {:continue, %{ctx | handshake: server}}
  end

  defp handle(packet, socket, ctx) do
    key = Agent.get(ctx.counter, & &1.key)
    {:ok, message} = EncryptedMessage.decrypt(key, packet, :client)

    case Service.classify(message.body) do
      {:container, inner} -> each_inner(inner, message, socket, ctx)
      _single -> handle_message(message, socket, key, ctx)
    end
  end

  # A container's messages are handled one by one, each with `container: id` added.
  defp each_inner([], _outer, _socket, ctx), do: {:continue, ctx}

  defp each_inner([inner | rest], outer, socket, ctx) do
    key = Agent.get(ctx.counter, & &1.key)
    message = Map.merge(outer, %{msg_id: inner.msg_id, seq_no: inner.seq_no, body: inner.body})

    case handle_message(Map.put(message, :container, outer.msg_id), socket, key, ctx) do
      {:continue, next} -> each_inner(rest, outer, socket, next)
      :closed -> :closed
    end
  end

  defp handle_message(message, socket, key, ctx) do
    if future_salts?(message.body) do
      send(ctx.test, {:fake_dc_salts, message})
      run(salt_answer(message, ctx), socket, key, message, ctx)
    else
      send(ctx.test, {:fake_dc, message})
      handle_other(message, socket, key, ctx)
    end
  end

  defp handle_other(message, socket, key, ctx) do
    if subscribes?(message.body), do: Agent.update(ctx.counter, &%{&1 | last: {socket, message}})
    if ack?(message.body), do: {:continue, ctx}, else: respond(message, socket, key, ctx)
  end

  defp respond(message, socket, key, ctx) do
    calls = Agent.get_and_update(ctx.counter, &{&1.calls, %{&1 | calls: &1.calls + 1}})
    actions = ctx.respond.(message, %{calls: calls})
    run(actions, socket, key, message, ctx)
  end

  defp future_salts?(body),
    do: match?(<<0xB921BD04::little-32, _num::binary>>, IO.iodata_to_binary(body))

  defp salt_answer(message, ctx) do
    case Agent.get_and_update(ctx.counter, &pop_salt_answer/1) do
      nil -> [{:send_unacked, future_salts(message, ctx)}]
      :ignore -> []
      {:bad_salt, salt} -> [{:send_unacked, bad_salt(message, salt)}]
    end
  end

  defp pop_salt_answer(%{salt_answers: [answer | rest]} = state),
    do: {answer, %{state | salt_answers: rest}}

  defp pop_salt_answer(state), do: {nil, state}

  defp bad_salt(message, salt) do
    encode(%{
      _: :bad_server_salt,
      bad_msg_id: message.msg_id,
      bad_msg_seqno: message.seq_no,
      error_code: 48,
      new_server_salt: salt
    })
  end

  defp future_salts(message, ctx) do
    {now, salts} =
      case Agent.get(ctx.counter, & &1.future_salts) do
        nil -> hourly(System.os_time(:second))
        set -> set
      end

    listed = for salt <- salts, do: Map.put(salt, :_, :future_salt)
    encode(%{_: :future_salts, req_msg_id: message.msg_id, now: now, salts: listed})
  end

  defp hourly(now) do
    salts =
      for n <- 0..3 do
        %{valid_since: now + n * 3_600, valid_until: now + (n + 1) * 3_600, salt: n + 100}
      end

    {now, salts}
  end

  defp run([], _socket, _key, _message, ctx), do: {:continue, ctx}

  defp run([:close | _rest], socket, _key, _message, _ctx) do
    :gen_tcp.close(socket)
    :closed
  end

  defp run([{:raw, bytes} | rest], socket, key, message, ctx) do
    :ok = :gen_tcp.send(socket, bytes)
    run(rest, socket, key, message, ctx)
  end

  defp run([{:send_as, msg_id, body} | rest], socket, key, message, ctx) do
    header = %{salt: message.salt, session_id: message.session_id, msg_id: msg_id, seq_no: 1}
    packet = EncryptedMessage.encrypt(key, header, body, :server)
    :ok = :gen_tcp.send(socket, frame(packet))
    run(rest, socket, key, message, ctx)
  end

  defp run([{kind, body} | rest], socket, key, message, ctx)
       when kind in [:send, :send_unacked] do
    # An even seq_no isn't content-related: the client doesn't ack it.
    header = %{
      salt: message.salt,
      session_id: message.session_id,
      msg_id: next_msg_id(ctx),
      seq_no: if(kind == :send, do: 1, else: 0)
    }

    packet = EncryptedMessage.encrypt(key, header, body, :server)
    :ok = :gen_tcp.send(socket, frame(packet))
    run(rest, socket, key, message, ctx)
  end

  # Telegram sends updates to a connection once an API request on it asks for them: a file
  # request doesn't, nor one inside invokeWithoutUpdates (what a media session opens with).
  defp subscribes?(body) do
    bytes = IO.iodata_to_binary(body)

    case Api.decode(bytes) do
      {:ok, request} -> subscribing?(request)
      {:error, _service} -> false
    end
  end

  defp subscribing?(%{_: :invokeWithoutUpdates}), do: false

  defp subscribing?(%{_: wrapper, query: query})
       when wrapper in [:invokeWithLayer, :initConnection],
       do: subscribing?(query)

  defp subscribing?(%{_: name}) do
    method = Atom.to_string(name)
    not String.starts_with?(method, "upload.")
  end

  defp ack?(<<0x62D6B459::little-32, _rest::binary>>), do: true
  defp ack?(_body), do: false

  # Server message ids are odd: here `4k + 1`, increasing.
  defp next_msg_id(ctx) do
    Agent.get_and_update(ctx.counter, fn state ->
      id = max(MsgId.next(state.server_msg_id, 0), state.server_msg_id + 4)
      {id + 1, %{state | server_msg_id: id}}
    end)
  end

  defp frame(packet), do: Intermediate.frame(packet)
end
