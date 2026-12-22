defmodule Telixir.Client.Conversation.Server do
  @moduledoc """
  One open `Telixir.conversation/4`: holds what arrived in its chat until the caller asks for it.

  It registers in `Telixir.Client.Conversations` under `{client, chat_id}` (one per chat), and the
  updates engine sends it the chat's new messages, edits and read receipts
  (`{:telixir_conversation, kind, payload, entities}`) from the moment it starts, so nothing that
  arrives before a wait is missed. Each message is handed out once, in order; one that
  doesn't match a wait stays for the next. One wait at a time: a second one is refused.

  Nothing the conversation takes from the client's handlers is lost:

    * at most `max_messages` unread messages wait; past that, a new one goes to the handlers
      instead, and the next wait says so (`:conversation_overflow`), once
    * edits keep the latest `max_messages`; older ones are dropped (an edit is a snapshot)
    * when it ends (`close`, its caller exits, or `:total_timeout`), it leaves the registry
      first and hands the messages it took but nobody read back to the handlers

  It ends with the conversation's function, when its caller exits (it monitors it), or at the
  conversation's `:total_timeout`.
  """

  use GenServer, restart: :temporary

  alias Telixir.Client.Conversations
  alias Telixir.Client.Subscribers
  alias Telixir.MTProto.Redact

  @typedoc "What a wait is for."
  @type wait :: :response | {:reply, integer()} | {:edit, integer() | nil} | {:read, integer()}

  @doc "Starts the conversation of `owner` in `chat_id` of `client`."
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @doc "Closes the conversation `pid`: it hands back what it took, then stops. Fine if gone."
  @spec close(pid()) :: :ok
  def close(pid) do
    GenServer.call(pid, :close)
  catch
    :exit, _gone_already -> :ok
  end

  # Crash reports and :sys.get_status show no message content or personal data.
  @impl GenServer
  def format_status(status), do: Redact.format_status(status)

  # Each callback raises again what it raises, with no arguments in the stack trace
  # (Telixir.MTProto.Redact.reraise/3): they hold messages and state.
  # A start error reaches the starter and the supervisor with no format_status/1: the
  # reason is redacted too.
  @impl GenServer
  def init(args) do
    do_init(args)
  catch
    kind, reason -> Redact.reraise_redacted(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def terminate(reason, state) do
    do_terminate(reason, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_info(message, state) do
    do_handle_info(message, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_call(request, from, state) do
    do_handle_call(request, from, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  defp do_init(args) do
    case Conversations.register(args.client, args.chat_id, args.handlers) do
      :ok ->
        _ref = Process.monitor(args.owner)
        _timer = expire(args.total_timeout)
        {:ok, initial(args)}

      :already_open ->
        :ignore
    end
  end

  defp initial(args) do
    %{
      client: args.client,
      chat_id: args.chat_id,
      handlers: args.handlers,
      self_id: args.self_id,
      max: args.max_messages,
      responses: :queue.new(),
      edits: :queue.new(),
      overflow?: false,
      sent: MapSet.new(),
      read_max: 0,
      last_in: nil,
      last_sent: nil,
      waiter: nil
    }
  end

  defp expire(:infinity), do: :ok
  defp expire(ms), do: Process.send_after(self(), :expired, ms)

  # In Saved Messages, what we send comes back as not outgoing: it may already be waiting.
  defp do_handle_call({:sent, id}, _from, state) do
    responses = :queue.filter(&(&1.message.id != id), state.responses)
    sent = MapSet.put(state.sent, id)
    {:reply, :ok, %{state | sent: sent, responses: responses, last_sent: id}}
  end

  defp do_handle_call(:last_in, _from, state), do: {:reply, state.last_in, state}
  defp do_handle_call(:last_sent, _from, state), do: {:reply, state.last_sent, state}
  defp do_handle_call(:close, _from, state), do: {:stop, :normal, :ok, state}

  defp do_handle_call(
         {:wait, _wanted, _timeout},
         _from,
         %{waiter: {_other, _waiting, _timer}} = state
       ) do
    message = "another wait is in progress in this conversation: one at a time"
    {:reply, {:error, Telixir.Error.new(:wait_pending, message)}, state}
  end

  defp do_handle_call({:wait, _wait, _timeout}, _from, %{overflow?: true} = state),
    do: {:reply, {:error, overflow(state)}, %{state | overflow?: false}}

  defp do_handle_call({:wait, wait, timeout}, from, state) do
    case take(state, wait) do
      {:ok, value, state} ->
        {:reply, {:ok, value}, state}

      :none ->
        timer = Process.send_after(self(), {:wait_timeout, from}, timeout)
        {:noreply, %{state | waiter: {from, wait, timer}}}
    end
  end

  defp do_handle_info({:telixir_conversation, kind, payload, entities}, state) do
    added = add(state, kind, payload, entities)
    {:noreply, serve(added)}
  end

  defp do_handle_info({:wait_timeout, from}, %{waiter: {from, _wait, _timer}} = state) do
    GenServer.reply(from, {:error, Telixir.Error.new(:timeout, "nothing arrived in time")})
    {:noreply, %{state | waiter: nil}}
  end

  defp do_handle_info({:wait_timeout, _old}, state), do: {:noreply, state}

  defp do_handle_info(:expired, state) do
    reply_waiter(state, {:error, Telixir.Error.new(:timeout, "the conversation's time is up")})
    {:stop, :normal, state}
  end

  defp do_handle_info({:DOWN, _ref, :process, _owner, _reason}, state),
    do: {:stop, :normal, state}

  # Out of the registry first, so nothing more is taken; then what was taken but not read
  # goes back to the handlers.
  defp do_terminate(_reason, state) do
    :ok = Conversations.unregister(state.client, state.chat_id)
    unread = for entry <- :queue.to_list(state.responses), entry.taken?, do: entry.raw
    hand_back(state, unread)
  end

  # --- arrivals ------------------------------------------------------------------------------

  # In Saved Messages everything is yours, whatever the `out` flag says: what the
  # conversation didn't send itself is the answer (typed on another device, say).
  defp add(%{chat_id: chat_id, self_id: chat_id} = state, :message, message, entities),
    do: response(state, message, entities)

  defp add(state, :read, max_id, _entities), do: %{state | read_max: max(state.read_max, max_id)}

  defp add(state, kind, message, entities) do
    if Conversations.own?(message), do: state, else: arrived(state, kind, message, entities)
  end

  defp arrived(state, :message, message, entities), do: response(state, message, entities)

  # The latest edits only: an older edit of a message is superseded by a newer one.
  defp arrived(state, :edit, message, entities) do
    message = Telixir.Message.from_tl(message, entities, state.client, state.self_id)
    edits = :queue.in(message, state.edits)

    if :queue.len(edits) > state.max,
      do: %{state | edits: :queue.drop(edits)},
      else: %{state | edits: edits}
  end

  defp response(state, tl, entities) do
    message = Telixir.Message.from_tl(tl, entities, state.client, state.self_id)
    # Telixir.Client.Conversations took it from the handlers: what's not read goes back to them.
    entry = %{message: message, raw: {tl, entities}, taken?: taken?(state, tl)}

    cond do
      MapSet.member?(state.sent, message.id) ->
        state

      :queue.len(state.responses) >= state.max ->
        if entry.taken?, do: :ok = hand_back(state, [entry.raw])
        %{state | overflow?: true}

      true ->
        responses = :queue.in(entry, state.responses)
        %{state | responses: responses, last_in: max_id(state.last_in, message.id)}
    end
  end

  defp taken?(%{handlers: :skip}, tl), do: not Conversations.own?(tl)
  defp taken?(_state, _tl), do: false

  defp hand_back(_state, []), do: :ok

  defp hand_back(state, raws) do
    deliveries = for {tl, entities} <- raws, do: {new_message(tl), entities}
    Subscribers.deliver_to_handlers(state.client, deliveries)
  end

  defp new_message(%{peer_id: %{_: :peerChannel}} = tl),
    do: %{_: :updateNewChannelMessage, message: tl, pts: 0, pts_count: 0}

  defp new_message(tl), do: %{_: :updateNewMessage, message: tl, pts: 0, pts_count: 0}

  defp max_id(nil, id), do: id
  defp max_id(last, id), do: max(last, id)

  # A waiting caller gets what just arrived, if it's what it waits for.
  defp serve(%{waiter: nil} = state), do: state

  defp serve(%{overflow?: true, waiter: {from, _wait, timer}} = state) do
    _left = Process.cancel_timer(timer)
    GenServer.reply(from, {:error, overflow(state)})
    %{state | waiter: nil, overflow?: false}
  end

  defp serve(%{waiter: {from, wait, timer}} = state) do
    case take(state, wait) do
      {:ok, value, state} ->
        _left = Process.cancel_timer(timer)
        GenServer.reply(from, {:ok, value})
        %{state | waiter: nil}

      :none ->
        state
    end
  end

  # --- what a wait takes ---------------------------------------------------------------------

  defp take(state, :response), do: take_from(state, :responses, fn _any -> true end)
  defp take(state, {:reply, to}), do: take_from(state, :responses, &(&1.reply_to_id == to))
  defp take(state, {:edit, nil}), do: take_from(state, :edits, fn _any -> true end)
  defp take(state, {:edit, id}), do: take_from(state, :edits, &(&1.id == id))
  defp take(%{read_max: read} = state, {:read, id}) when read >= id, do: {:ok, :read, state}
  defp take(_state, {:read, _id}), do: :none

  defp take_from(state, key, match?) do
    queue = Map.fetch!(state, key)
    list = :queue.to_list(queue)
    message_of = if key == :responses, do: & &1.message, else: & &1

    case Enum.split_while(list, &(not match?.(message_of.(&1)))) do
      {_before, []} ->
        :none

      {before, [found | rest]} ->
        left = :queue.from_list(before ++ rest)
        {:ok, message_of.(found), Map.put(state, key, left)}
    end
  end

  defp reply_waiter(%{waiter: nil}, _reply), do: :ok
  defp reply_waiter(%{waiter: {from, _wait, _timer}}, reply), do: GenServer.reply(from, reply)

  defp overflow(state) do
    Telixir.Error.new(
      :conversation_overflow,
      "more than #{state.max} messages arrived without being read (:max_messages); " <>
        "the ones past that went to the client's handlers"
    )
  end
end
