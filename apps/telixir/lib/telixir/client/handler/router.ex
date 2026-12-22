defmodule Telixir.Client.Handler.Router do
  # Telixir.MTProto.Redact (the crash-report redaction every process holding personal data uses, a
  # leaf module with no dependencies of its own) makes the 11th: splitting this module to stay
  # under 10 would only hide it.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  One `Telixir.Handler`: subscribes to its client and routes each update to the worker of its chat
  (`Telixir.Client.Handler.Worker`), which runs the callbacks.

  The router holds each chat's waiting updates, not the worker's mailbox: a worker gets one
  update, runs it and asks for the next (`{:done, key}`). So a chat's updates run in order, at
  most `max_queue` of them wait per chat, and a worker that dies loses at most the update it
  was running. Updates are routed on their raw TL form (peer, `out` flag) without building
  anything; the worker builds the `Telixir.Message`.

  Workers run under a `DynamicSupervisor` linked to the router: when the router stops, they
  stop too. A worker that has been idle asks to stop (`{:idle, key, pid}`); the router agrees
  only when nothing is queued or running for that chat, so no update is sent to a worker on
  its way out.

  Deletions: Telegram names the chat for channels only. When the handler has
  `handle_delete/2`, the router remembers the chat of the last `:recent_messages` messages of
  private chats and basic groups (a map and a queue, in its own state: the updates engine
  does nothing more), and sends each deletion to the chat it belongs to; ids it doesn't know
  go to `:global`.
  """

  use GenServer

  alias Telixir.Client.Client
  alias Telixir.Client.Handler.Crash
  alias Telixir.Client.Handler.Recent
  alias Telixir.Client.Handler.Worker
  alias Telixir.Client.Subscribers
  alias Telixir.MTProto.Redact

  require Logger

  @new_message [:updateNewMessage, :updateNewChannelMessage]
  @edit_message [:updateEditMessage, :updateEditChannelMessage]

  @typedoc "Handler options, checked by `Telixir.Handler`."
  @type config :: %{
          module: module(),
          client: term(),
          arg: term(),
          outgoing: boolean() | :only,
          max_queue: pos_integer(),
          max_chats: pos_integer() | :infinity,
          idle_timeout: timeout(),
          recent_messages: non_neg_integer(),
          crash_details: boolean(),
          rate_limit: {pos_integer(), pos_integer()} | nil,
          wants: %{atom() => boolean()},
          name: GenServer.name() | nil
        }

  @doc "Starts the router of a handler."
  @spec start_link(config()) :: GenServer.on_start()
  def start_link(config) do
    # A burst leaves its queues' garbage on the heap: hibernating when quiet gives it back.
    opts = if config.name, do: [name: config.name], else: []
    GenServer.start_link(__MODULE__, config, [hibernate_after: 15_000] ++ opts)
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
  def handle_info(message, state) do
    do_handle_info(message, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  defp do_init(config) do
    # Every update of the account comes through here.
    Process.flag(:message_queue_data, :off_heap)
    {:ok, workers} = DynamicSupervisor.start_link(strategy: :one_for_one)
    :ok = Subscribers.subscribe(config.client, :handler)

    {:ok,
     %{
       config: config,
       wants: config.wants,
       workers: workers,
       chats: %{},
       refs: %{},
       self_id: nil,
       full?: false,
       recent: Recent.new(config.recent_messages)
     }}
  end

  defp do_handle_info({:telixir_update, _client, update, entities}, state) do
    ready = with_self_id(state)
    routed = routes(ready, update)
    remembered = remember(ready, update)

    {:noreply,
     for {key, kind, routed_update} <- routed, reduce: remembered do
       acc -> enqueue(acc, key, {kind, routed_update, entities, acc.self_id})
     end}
  end

  defp do_handle_info({:done, key}, state), do: {:noreply, next(state, key)}

  defp do_handle_info({:idle, key, pid}, state) do
    case state.chats do
      %{^key => %{pid: ^pid, busy?: false, size: 0} = chat} ->
        send(pid, :stop)
        Process.demonitor(chat.ref, [:flush])

        {:noreply,
         %{
           state
           | chats: Map.delete(state.chats, key),
             refs: Map.delete(state.refs, chat.ref),
             full?: false
         }}

      _busy_or_replaced ->
        {:noreply, state}
    end
  end

  defp do_handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _refs} -> {:noreply, state}
      {key, refs} -> {:noreply, worker_down(%{state | refs: refs}, key, reason)}
    end
  end

  defp do_handle_info(_message, state), do: {:noreply, state}

  # --- routing -------------------------------------------------------------------------------

  # Where an update goes: [{key, kind, update}], one per chat for deletions.
  defp routes(state, %{_: name, message: %{_: kind} = message} = update)
       when name in @new_message and kind in [:message, :messageService],
       do: wanted(state, :message, message, update)

  defp routes(state, %{_: name, message: %{_: kind} = message} = update)
       when name in @edit_message and kind in [:message, :messageService],
       do: wanted(state, :edit, message, update)

  defp routes(%{wants: %{delete: true}}, %{_: :updateDeleteChannelMessages} = update),
    do: [{Telixir.Peer.id(:channel, update.channel_id), :delete, update}]

  defp routes(%{wants: %{delete: true}} = state, %{_: :updateDeleteMessages} = update) do
    for {key, ids} <- Recent.group(state.recent, update.messages),
        do: {key, :delete, %{update | messages: ids}}
  end

  defp routes(%{wants: %{callback: true}}, %{_: :updateBotCallbackQuery, peer: peer} = update),
    do: [{Telixir.Peer.from_tl(peer), :callback, update}]

  defp routes(%{wants: %{member: true}}, %{_: :updateChannelParticipant} = update),
    do: [{Telixir.Peer.id(:channel, update.channel_id), :member, update}]

  defp routes(%{wants: %{member: true}}, %{_: :updateChatParticipant} = update),
    do: [{Telixir.Peer.id(:chat, update.chat_id), :member, update}]

  defp routes(%{wants: %{other: true}}, update), do: [{:global, :other, update}]
  defp routes(_state, _update), do: []

  defp wanted(%{wants: wants} = state, kind, message, update) do
    chat_id = Telixir.Peer.from_tl(message.peer_id)
    # Saved Messages (the chat with yourself) come with out: false; they're all yours.
    outgoing? = Telixir.TL.flag?(message, :out) or chat_id == state.self_id

    if Map.fetch!(wants, kind) and keep?(state.config.outgoing, outgoing?),
      do: [{chat_id, kind, update}],
      else: []
  end

  # The chats of recent messages in private chats and basic groups, whose deletions don't
  # say where they were (message ids are unique across them, per account).
  defp remember(%{wants: %{delete: true}} = state, %{_: :updateNewMessage, message: message}) do
    case message do
      %{id: id, peer_id: %{} = peer} ->
        %{state | recent: Recent.put(state.recent, id, Telixir.Peer.from_tl(peer))}

      _empty ->
        state
    end
  end

  defp remember(%{wants: %{delete: true}} = state, %{_: :updateDeleteMessages, messages: ids}),
    do: %{state | recent: Recent.forget(state.recent, ids)}

  defp remember(state, _update), do: state

  defp keep?(false, outgoing?), do: not outgoing?
  defp keep?(true, _outgoing?), do: true
  defp keep?(:only, outgoing?), do: outgoing?

  # The account's id, once the client knows it (no updates come before login).
  defp with_self_id(%{self_id: nil} = state) do
    case Client.user_id(state.config.client) do
      id when is_integer(id) -> %{state | self_id: id}
      _unknown -> state
    end
  end

  defp with_self_id(state), do: state

  # --- queues --------------------------------------------------------------------------------

  defp enqueue(state, key, item) do
    case Map.get(state.chats, key) do
      # An integer is below any atom, :infinity included: no limit then.
      nil when map_size(state.chats) >= state.config.max_chats ->
        full(state, item)

      nil ->
        start(state, key, :queue.new(), item)

      %{busy?: false} = chat ->
        run(state, key, chat, item)

      %{size: size} = chat when size >= state.config.max_queue ->
        drop(state, key, chat, item)

      chat ->
        put_chat(state, key, %{chat | queue: :queue.in(item, chat.queue), size: chat.size + 1})
    end
  end

  defp next(state, key) do
    case Map.get(state.chats, key) do
      %{queue: queue} = chat ->
        case :queue.out(queue) do
          {{:value, item}, rest} ->
            run(state, key, %{chat | queue: rest, size: chat.size - 1}, item)

          {:empty, _queue} ->
            put_chat(state, key, %{chat | busy?: false, dropping?: false})
        end

      nil ->
        state
    end
  end

  defp run(state, key, chat, item) do
    send(chat.pid, {:run, item})
    put_chat(state, key, %{chat | busy?: true})
  end

  defp start(state, key, queue, item) do
    args = %{router: self(), key: key, config: state.config}

    case DynamicSupervisor.start_child(state.workers, {Worker, args}) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        chat = %{
          pid: pid,
          ref: ref,
          busy?: false,
          queue: queue,
          size: :queue.len(queue),
          dropping?: false
        }

        run(%{state | refs: Map.put(state.refs, ref, key)}, key, chat, item)

      {:error, reason} ->
        Logger.error(
          "Telixir.Handler #{inspect(state.config.module)}: no worker for " <>
            "#{Crash.chat(state.config, key)} " <>
            "(#{reason(reason)}); #{type(item)} skipped"
        )

        state
    end
  end

  # One warning until a worker stops and frees a place: a flood of new chats is one line.
  defp full(%{full?: true} = state, _item), do: state

  defp full(state, item) do
    Logger.warning(
      "Telixir.Handler #{inspect(state.config.module)}: #{state.config.max_chats} chats have a " <>
        "worker (:max_chats); updates of new chats are skipped (#{type(item)} first) until " <>
        "one stops"
    )

    %{state | full?: true}
  end

  defp drop(state, key, %{dropping?: true} = chat, _item), do: put_chat(state, key, chat)

  defp drop(state, key, chat, item) do
    Logger.warning(
      "Telixir.Handler #{inspect(state.config.module)}: #{chat.size} updates wait in " <>
        "#{Crash.chat(state.config, key)}; dropping new ones (#{type(item)} first) until " <>
        "it catches up"
    )

    put_chat(state, key, %{chat | dropping?: true})
  end

  # A worker that died outside a callback (killed, say): what it was running is lost; the
  # rest of the chat goes on in a new worker.
  defp worker_down(state, key, reason) do
    chat = Map.fetch!(state.chats, key)
    chats = Map.delete(state.chats, key)

    # A worker stops normally while busy only when init_chat/2 failed: it logged that.
    if chat.busy? and reason != :normal do
      Logger.error(
        "Telixir.Handler #{inspect(state.config.module)}: the worker of " <>
          "#{Crash.chat(state.config, key)} " <>
          "stopped (#{reason(reason)}); the update it was running is lost"
      )
    end

    case :queue.out(chat.queue) do
      {{:value, item}, rest} -> start(%{state | chats: chats}, key, rest, item)
      {:empty, _queue} -> %{state | chats: chats, full?: false}
    end
  end

  defp put_chat(state, key, chat), do: %{state | chats: Map.put(state.chats, key, chat)}

  # Exit reasons can carry the handler's data: only their name is logged.
  defp reason({%{__exception__: true, __struct__: name}, _stack}), do: inspect(name)
  defp reason(%{__exception__: true, __struct__: name}), do: inspect(name)
  defp reason(atom) when is_atom(atom), do: inspect(atom)
  defp reason(_other), do: "an exit"

  defp type({_kind, %{_: name}, _entities, _self_id}), do: name
end
