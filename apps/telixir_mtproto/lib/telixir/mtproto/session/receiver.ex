defmodule Telixir.MTProto.Session.Receiver do
  # Each effect of the inbox goes to the module that carries it out.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The receiving side of `Telixir.MTProto.Session`: splits the TCP stream into packets, feeds the auth
  key exchange or decrypts messages, and carries out what `Telixir.MTProto.Session.Inbox` asks for.
  Every function returns a `:gen_statem` callback result.
  """

  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.Handshake
  alias Telixir.MTProto.PlainMessage
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Inbox
  alias Telixir.MTProto.Session.Outbox
  alias Telixir.MTProto.Session.Recovery
  alias Telixir.MTProto.Transport
  alias Telixir.MTProto.Transport.Intermediate

  @ack_batch 1024

  @doc "Handles bytes from the socket in `state`."
  @spec bytes(binary(), :handshake | :connected | :disconnected, Data.t()) :: Outbox.result()
  def bytes(bytes, state, data) do
    with {:ok, plain, transport} <- Transport.receive(data.transport, bytes),
         {:ok, packets, rest} <- Intermediate.feed(data.buffer, plain) do
      unpadded = Transport.unpad(transport, packets)
      packets(unpadded, state, %{data | buffer: rest, transport: transport}, [])
    else
      {:error, reason} -> Outbox.reconnect(data, {:transport, reason})
    end
  end

  defp packets([], _state, data, actions) do
    {next, timers} = Data.schedule_acks(data)
    {:keep_state, next, timers ++ actions}
  end

  defp packets([{:transport_error, -404} | _rest], _state, data, actions) do
    # The server doesn't know our auth key. Unauthenticated: see the `:unknown_key` option.
    next = unknown_key(data)
    with_actions(Outbox.reconnect(next, {:transport, -404}), actions)
  end

  defp packets([{:transport_error, code} | _rest], _state, data, actions),
    do: with_actions(Outbox.reconnect(data, {:transport, code}), actions)

  defp packets([packet | rest], :handshake, data, actions) do
    case handshake(data, packet) do
      {:keep_state, next} -> packets(rest, :handshake, next, actions)
      other -> with_actions(other, actions)
    end
  end

  defp packets([packet | rest], :connected, data, actions) do
    case EncryptedMessage.decrypt(data.auth_key, packet, :server) do
      {:ok, message} ->
        {next, effects} = Inbox.handle(data, message)

        effects
        |> Enum.reduce({next, actions}, &effect/2)
        |> continue(rest)

      {:error, _reason} ->
        packets(rest, :connected, data, actions)
    end
  end

  defp packets(_packets, _state, data, actions), do: {:keep_state, data, actions}

  defp continue({:disconnected, result, actions}, _rest), do: with_actions(result, actions)

  defp continue({%{ack_count: count} = data, actions}, rest) when count >= @ack_batch do
    case Outbox.flush_acks(data) do
      {:keep_state, next} -> packets(rest, :connected, next, actions)
      disconnected -> with_actions(disconnected, actions)
    end
  end

  defp continue({data, actions}, rest), do: packets(rest, :connected, data, actions)

  defp effect(_effect, {:disconnected, _result, _actions} = stopped), do: stopped

  defp effect({:reply, from, reply}, {data, actions}),
    do: {data, [{:reply, from, reply} | actions]}

  defp effect({:update, body}, {data, actions}) do
    Outbox.notify(data, {:update, body})
    {data, actions}
  end

  defp effect(:new_session, {data, actions}) do
    Outbox.notify(data, :new_session)
    {data, actions}
  end

  defp effect({:timer, timer}, {data, actions}), do: {data, [timer | actions]}

  defp effect({:resend, msg_id}, {data, actions}), do: sent(Outbox.resend(data, msg_id), actions)

  defp effect({:repeat, msg_ids}, {data, actions}),
    do: sent(Recovery.repeat(data, msg_ids), actions)

  defp effect({:send, body}, {data, actions}),
    do: sent(Outbox.send_service(data, body, false), actions)

  defp sent({:keep_state, next}, actions), do: {next, actions}
  defp sent(disconnected, actions), do: {:disconnected, disconnected, actions}

  defp handshake(data, packet) do
    with {:ok, _msg_id, body} <- PlainMessage.unwrap(packet),
         {:send, handshake, next_body} <- Handshake.handle(data.handshake, body) do
      Outbox.send_plain(%{data | handshake: handshake}, next_body)
    else
      {:ok, result} -> authorized(data, result)
      {:error, error} -> Outbox.reconnect(data, error.reason)
      :error -> Outbox.reconnect(data, {:decode, :not_plain_message})
    end
  end

  defp authorized(data, result) do
    Outbox.notify(data, {:auth_key, result})

    next = %{
      data
      | handshake: nil,
        auth_key: result.auth_key,
        salt: result.server_salt,
        time_offset: result.time_offset
    }

    {:next_state, :connected, next}
  end

  defp unknown_key(%{unknown_key: :ask, auth_key: %{id: id}} = data) do
    streak = data.unknown_key_streak + 1
    Outbox.notify(data, {:auth_key_unknown, id, streak})
    %{data | unknown_key_streak: streak}
  end

  # A forged -404 on each reconnect would cost a new key each time (a DH exchange, and the
  # owner's work for it): one new key per `forget_interval`, at most. Until then the key is
  # kept, as with `:ask`.
  defp unknown_key(%{unknown_key: {:forget, interval, last}} = data) do
    now = System.monotonic_time(:millisecond)

    if is_nil(last) or now - last >= interval,
      do: %{data | auth_key: nil, salt: nil, unknown_key: {:forget, interval, now}},
      else: data
  end

  defp unknown_key(data), do: data

  defp with_actions({:keep_state, data}, actions), do: {:keep_state, data, actions}
  defp with_actions({:next_state, state, data}, actions), do: {:next_state, state, data, actions}
end
