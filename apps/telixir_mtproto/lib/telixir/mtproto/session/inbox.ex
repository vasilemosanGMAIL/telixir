defmodule Telixir.MTProto.Session.Inbox do
  @moduledoc """
  Handles decrypted messages for `Telixir.MTProto.Session`, without I/O: updates the state and returns
  the effects for the session to carry out.

  Effects:

    * `{:reply, from, reply}` - answer a waiting caller
    * `{:resend, msg_id}` - send a pending request again (after a salt or clock correction)
    * `{:update, body}` - pass a non-service message (an update) to the owner
    * `:new_session` - tell the owner the server started a new session (`new_session_created`):
      updates may have been missed, so the layer above should catch up
    * `{:timer, action}` - start a `:gen_statem` timer: the plan for the salts to come
      (`future_salts`, `Telixir.MTProto.Session.Salts`), or, after a `bad_server_salt`, which means
      that plan is out of date, a request for them again

  Messages from another session id, or with an even message id (server message ids are odd),
  are dropped as the spec requires. So is a message handled before (`Telixir.MTProto.Session.Seen`):
  a replayed packet, or the server resending what it got no ack for. That one is only acked
  again, so the server stops resending it.

  Results and updates are slices of the decrypted message. When one is less than half of the
  bytes it points into (a result inside a container, say), it's copied, so a caller that keeps
  it doesn't also keep the rest of the container alive.
  """

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Salts
  alias Telixir.MTProto.Session.Seen

  # bad_msg_notification codes: msg_id too low / too high (our clock is off).
  @clock_errors [16, 17]
  # seq_no too low / too high, and container issues: resend with fresh numbering.
  @resend_errors [32, 33, 34, 35, 64]

  @typedoc "Something for the session to do."
  @type effect ::
          {:reply, :gen_statem.from(), {:ok, binary()} | :ok | {:error, Error.t()}}
          | {:resend, integer()}
          | {:update, binary()}
          | :new_session
          | {:timer, :gen_statem.action()}

  @doc "Handles one decrypted message."
  @spec handle(Data.t(), Telixir.MTProto.EncryptedMessage.t()) :: {Data.t(), [effect()]}
  def handle(%Data{session_id: session_id} = data, %{session_id: session_id} = message)
      when rem(message.msg_id, 2) == 1 do
    case Seen.check(data.seen, message.msg_id) do
      {:new, seen} ->
        # Only a message taken here shows the connection and key work (Data.alive/1): a
        # replayed one, or one of another session, decrypts too.
        alive = Data.alive(data)
        {next, effects} = handle_one(%{alive | seen: seen}, message)
        {next, :lists.reverse(effects)}

      :seen ->
        {ack_again(data, message), []}
    end
  end

  def handle(data, _message), do: {data, []}

  defp handle_one(data, %{msg_id: msg_id, seq_no: seq_no, body: body}) do
    acked = Data.ack_later(data, msg_id, seq_no)
    dispatch(Service.classify(body), msg_id, acked, [])
  end

  defp ack_again(data, %{msg_id: msg_id, seq_no: seq_no, body: body}) do
    acked = Data.ack_later(data, msg_id, seq_no)

    case Service.classify(body) do
      {:container, messages} ->
        Enum.reduce(messages, acked, &Data.ack_later(&2, &1.msg_id, &1.seq_no))

      _other ->
        acked
    end
  end

  defp dispatch({:container, messages}, _msg_id, data, effects) do
    Enum.reduce(messages, {data, effects}, fn message, {acc, acc_effects} ->
      acked = Data.ack_later(acc, message.msg_id, message.seq_no)
      dispatch(Service.classify(message.body), message.msg_id, acked, acc_effects)
    end)
  end

  defp dispatch({:rpc_result, req_msg_id, result}, _msg_id, data, effects) do
    case Data.take(data, req_msg_id) do
      {%{from: from}, next} -> {next, [{:reply, from, rpc_reply(result)} | effects]}
      {nil, next} -> {next, effects}
    end
  end

  defp dispatch({:service, object}, msg_id, data, effects),
    do: service(object, msg_id, data, effects)

  defp dispatch({:update, body}, _msg_id, data, effects),
    do: {data, [{:update, compact(body)} | effects]}

  defp dispatch({:invalid, _error}, _msg_id, data, effects), do: {data, effects}

  defp service(%{_: :bad_server_salt} = notice, _msg_id, data, effects) do
    next = Data.put_salt(data, notice.new_server_salt)
    {next, [{:timer, Salts.fetch(0)}, {:resend, notice.bad_msg_id} | effects]}
  end

  defp service(%{_: :bad_msg_notification, error_code: code} = notice, msg_id, data, effects)
       when code in @clock_errors do
    {Data.sync_clock(data, msg_id), [{:resend, notice.bad_msg_id} | effects]}
  end

  defp service(%{_: :bad_msg_notification, error_code: code} = notice, _msg_id, data, effects)
       when code in @resend_errors,
       do: {data, [{:resend, notice.bad_msg_id} | effects]}

  defp service(%{_: :bad_msg_notification} = notice, _msg_id, data, effects) do
    error = {:error, Error.new({:bad_msg, notice.error_code})}
    fail(data, notice.bad_msg_id, error, effects)
  end

  defp service(%{_: :new_session_created, server_salt: salt}, _msg_id, data, effects),
    do: {Data.put_salt(data, salt), [:new_session | effects]}

  defp service(%{_: :pong, msg_id: ping_msg_id}, _msg_id, data, effects),
    do: reply_to(data, ping_msg_id, :ok, effects)

  defp service(%{_: :future_salts, now: now, salts: salts}, _msg_id, data, effects) do
    case Salts.plan(now, salts) do
      {nil, [timer]} -> {data, [{:timer, timer} | effects]}
      {salt, [timer]} -> {Data.put_salt(data, salt), [{:timer, timer} | effects]}
    end
  end

  defp service(%{_: name} = info, _msg_id, data, effects)
       when name in [:msg_detailed_info, :msg_new_detailed_info],
       do: {Data.queue_ack(data, info.answer_msg_id), effects}

  # msgs_ack, msgs_state_info and the like need no action yet.
  defp service(_object, _msg_id, data, effects), do: {data, effects}

  defp reply_to(data, msg_id, reply, effects) do
    case Data.take(data, msg_id) do
      {%{from: from}, next} -> {next, [{:reply, from, reply} | effects]}
      {nil, next} -> {next, effects}
    end
  end

  # A rejected message fails its caller; a rejected container fails every request in it.
  defp fail(data, msg_id, error, effects) do
    case Data.take(data, msg_id) do
      {%{from: from}, next} -> {next, [{:reply, from, error} | effects]}
      {nil, next} -> fail_container(next, msg_id, error, effects)
    end
  end

  # Rare, so a scan of the pending requests.
  defp fail_container(data, container_id, error, effects) do
    ids = for {msg_id, %{container: ^container_id}} <- data.pending, do: msg_id
    sorted = :lists.sort(ids)

    Enum.reduce(sorted, {data, effects}, fn msg_id, {acc, acc_effects} ->
      reply_to(acc, msg_id, error, acc_effects)
    end)
  end

  defp rpc_reply({:ok, bytes}), do: {:ok, compact(bytes)}
  defp rpc_reply({:rpc_error, code, message}), do: {:error, Error.new({:rpc, code, message})}
  defp rpc_reply({:invalid, error}), do: {:error, Error.new({:decode, error.reason})}

  defp compact(bytes) do
    if :binary.referenced_byte_size(bytes) > 2 * byte_size(bytes),
      do: :binary.copy(bytes),
      else: bytes
  end
end
