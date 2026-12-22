defmodule Bench.LoadServer do
  @moduledoc """
  Loopback-only fake Telegram responder with cached synthetic keys and bounded accounting.
  It never forwards decrypted packets to the runner or records per-request histories.
  """

  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.Transport.Intermediate

  @doc """
  Starts a multi-connection server. Cached keys deliberately exclude auth setup costs.
  `payload_bytes` sizes `help.getAppConfig` answers; `part_bytes` sizes the random file part
  that `upload.saveFilePart` requests must carry exactly (checked byte for byte).
  """
  @spec start(non_neg_integer(), pos_integer()) :: map()
  def start(payload_bytes, part_bytes \\ 512 * 1024) do
    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        ip: {127, 0, 0, 1},
        reuseaddr: true,
        # Thousands of accounts connect at once in bench/account_memory.exs; the default
        # backlog of 5 makes Windows refuse and retry their connections for seconds.
        backlog: 1024,
        nodelay: true
      ])

    {:ok, port} = :inet.port(socket)
    table = :ets.new(:load_connections, [:set, :public])
    :ets.insert(table, {:mode, :healthy})
    stats = :counters.new(5, [:write_concurrency])

    auth = %{
      auth_key: Telixir.MTProto.AuthKey.new(:crypto.strong_rand_bytes(256)),
      server_salt: <<1::64>>,
      time_offset: 0
    }

    config = Telixir.TL.Defaults.object(:config, this_dc: 2, dc_options: [])

    server = %{
      listener: socket,
      port: port,
      table: table,
      stats: stats,
      auth: auth,
      config: Telixir.TL.Api.encode(config),
      payload: :binary.copy("x", payload_bytes),
      # Random, so the part can't be compressed and any corruption changes it.
      part: :crypto.strong_rand_bytes(part_bytes)
    }

    acceptor =
      spawn_link(fn ->
        receive do
          :start -> accept(server)
        end
      end)

    :ok = :gen_tcp.controlling_process(socket, acceptor)
    send(acceptor, :start)
    Map.put(server, :acceptor, acceptor)
  end

  @doc "Changes fault injection for the next phase."
  @spec mode(map(), :healthy | :silent | :reconnect | :server_error) :: :ok
  def mode(server, mode) do
    :ets.insert(server.table, {:mode, mode})
    :ok
  end

  @doc "Returns aggregate server counts, without storing request identifiers."
  @spec counts(map()) :: map()
  def counts(server) do
    %{
      received: :counters.get(server.stats, 1),
      answered: :counters.get(server.stats, 2),
      silenced: :counters.get(server.stats, 3),
      forced_disconnects: :counters.get(server.stats, 4),
      server_errors: :counters.get(server.stats, 5)
    }
  end

  @doc "Connection handler pids (for attributing server CPU in profiles)."
  @spec handlers(map()) :: [pid()]
  def handlers(server) do
    for {{:connection, pid}, true} <- :ets.tab2list(server.table), do: pid
  end

  @doc """
  Forgets which sessions were already disconnected, so the next `:reconnect` phase closes
  every session once more (the soak run reuses the same sessions across cycles).
  """
  @spec reset_reconnects(map()) :: :ok
  def reset_reconnects(server) do
    :ets.match_delete(server.table, {{:closed, :_}, true})
    :ok
  end

  @doc "Closes all sockets and handlers and releases the table."
  @spec stop(map()) :: :ok
  def stop(server) do
    :gen_tcp.close(server.listener)
    for {{:connection, pid}, true} <- :ets.tab2list(server.table), do: Process.exit(pid, :kill)
    ref = Process.monitor(server.acceptor)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      1000 ->
        Process.unlink(server.acceptor)
        Process.exit(server.acceptor, :kill)
    end

    :ets.delete(server.table)
    :ok
  end

  defp accept(server) do
    case :gen_tcp.accept(server.listener) do
      {:ok, socket} ->
        handler =
          spawn(fn ->
            receive do
              {:socket, socket} -> serve(socket, server)
            end
          end)

        :ets.insert(server.table, {{:connection, handler}, true})
        :ok = :gen_tcp.controlling_process(socket, handler)
        send(handler, {:socket, socket})
        accept(server)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, server) do
    try do
      with {:ok, <<0xEE, 0xEE, 0xEE, 0xEE>>} <- :gen_tcp.recv(socket, 4, 10_000) do
        packets(socket, server, 0)
      end
    after
      :gen_tcp.close(socket)

      if :ets.info(server.table) != :undefined,
        do: :ets.delete(server.table, {:connection, self()})
    end
  end

  defp packets(socket, server, last_id) do
    with {:ok, <<size::little-32>>} when size <= 16 * 1024 * 1024 <-
           :gen_tcp.recv(socket, 4, 75_000),
         {:ok, packet} <- :gen_tcp.recv(socket, size, 10_000),
         {:ok, message} <- EncryptedMessage.decrypt(server.auth.auth_key, packet, :client) do
      case dispatch_all(socket, server, inner(message), last_id) do
        {:ok, next_id} -> packets(socket, server, next_id)
        :close -> :ok
      end
    else
      _closed -> :ok
    end
  end

  # The session sends requests that arrive together in one msg_container.
  defp inner(message) do
    case Telixir.MTProto.Service.classify(message.body) do
      {:container, messages} ->
        for item <- messages, do: %{message | msg_id: item.msg_id, body: item.body}

      _single ->
        [message]
    end
  end

  defp dispatch_all(_socket, _server, [], last), do: {:ok, last}

  defp dispatch_all(socket, server, [message | rest], last) do
    case dispatch(socket, server, message, last) do
      {:ok, next} -> dispatch_all(socket, server, rest, next)
      :close -> :close
    end
  end

  defp dispatch(_socket, _server, %{body: <<0x62D6B459::little-32, _rest::binary>>}, last),
    do: {:ok, last}

  # Keepalive pings (every 60 s): answered with a pong, so idle accounts stay connected.
  defp dispatch(socket, server, %{body: <<0xF3427B8C::little-32, _rest::binary>>} = message, last) do
    {:ok, %{ping_id: ping_id}} = Telixir.TL.MTProto.decode(message.body)
    pong = Telixir.TL.MTProto.encode(%{_: :pong, msg_id: message.msg_id, ping_id: ping_id})
    send_body(socket, server, message, pong, last)
  end

  # get_future_salts (a few seconds after connecting, then about daily): the salt in use,
  # valid for a day and a half, so the session keeps it.
  defp dispatch(socket, server, %{body: <<0xB921BD04::little-32, _rest::binary>>} = message, last) do
    <<salt::little-signed-64>> = message.salt
    now = System.os_time(:second)
    future = %{_: :future_salt, valid_since: now - 60, valid_until: now + 129_600, salt: salt}
    answer = %{_: :future_salts, req_msg_id: message.msg_id, now: now, salts: [future]}
    send_body(socket, server, message, Telixir.TL.MTProto.encode(answer), last)
  end

  defp dispatch(socket, server, message, last) do
    request = message.body |> Telixir.TL.Api.decode!() |> unwrap()

    case request do
      %{_: :"help.getConfig"} ->
        reply(socket, server, message, server.config, last)

      %{_: :"help.getAppConfig", hash: hash} ->
        rpc(socket, server, message, {:hash, hash}, last)

      %{_: :"upload.saveFilePart", bytes: bytes} ->
        rpc(socket, server, message, {:part, bytes}, last)
    end
  end

  defp rpc(socket, server, message, request, last) do
    :counters.add(server.stats, 1, 1)
    [{:mode, mode}] = :ets.lookup(server.table, :mode)

    cond do
      mode == :server_error ->
        :counters.add(server.stats, 5, 1)
        error = Telixir.TL.MTProto.encode(%{_: :rpc_error, error_code: 500, error_message: "INTERNAL"})
        reply(socket, server, message, error, last)

      mode == :silent ->
        :counters.add(server.stats, 3, 1)
        {:ok, last}

      mode == :reconnect and :ets.insert_new(server.table, {{:closed, message.session_id}, true}) ->
        :counters.add(server.stats, 4, 1)
        :close

      true ->
        next = reply(socket, server, message, answer(server, request), last)
        :counters.add(server.stats, 2, 1)
        next
    end
  end

  defp answer(server, {:hash, hash}) do
    Telixir.TL.Api.encode(%{
      _: :"help.appConfig",
      hash: hash,
      config: %{_: :jsonString, value: server.payload}
    })
  end

  # boolFalse tells the runner the part arrived corrupted or with the wrong size.
  defp answer(server, {:part, bytes}), do: Telixir.TL.Binary.encode_bool(bytes == server.part)

  defp reply(socket, server, message, result, last) do
    body = [<<0xF35C6D01::little-32, message.msg_id::little-64>>, result]
    send_body(socket, server, message, body, last)
  end

  defp send_body(socket, server, message, body, last) do
    id = max(Telixir.MTProto.MsgId.next(last, 0), last + 4)
    header = %{salt: message.salt, session_id: message.session_id, msg_id: id + 1, seq_no: 1}
    packet = EncryptedMessage.encrypt(server.auth.auth_key, header, body, :server)

    case :gen_tcp.send(socket, Intermediate.frame(packet)) do
      :ok -> {:ok, id}
      {:error, _closed} -> :close
    end
  end

  defp unwrap(%{_: name, query: query}) when name in [:invokeWithLayer, :initConnection],
    do: unwrap(query)

  defp unwrap(request), do: request
end
