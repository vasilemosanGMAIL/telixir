defmodule Telixir.Client.Handler.Worker do
  @moduledoc """
  One chat of a `Telixir.Handler`: builds each update's `Telixir.Message` and runs the callback, one
  update at a time, as `Telixir.Client.Handler.Router` sends them, keeping the chat's state.

  `init_chat/2` runs in the worker, after it started (`handle_continue`): a slow one (a
  database load, say) holds up its own chat only, never the router or the other chats. If it
  fails, the worker logs it without content, skips the update it was started for and stops.

  A callback that raises, throws or exits is caught: the update is skipped, the crash logged
  without content, and the chat's state starts again from `init_chat/2`. After `idle_timeout`
  without updates, the worker asks the router to stop it.

  A second after its last update the worker hibernates, so what that update held (its users
  and chats, the message it built) doesn't stay in memory until `idle_timeout`: a busy chat
  doesn't hibernate between updates, and a quiet one costs about a kilobyte. The rest of
  `idle_timeout` runs on a timer, started then.

  Both failures are also a `[:telixir, :handler, :exception]` event (`Telixir.Telemetry`), with the same
  redaction as the log: the exception's name and the code locations, no content.
  """

  use GenServer, restart: :temporary

  alias Telixir.Client.Handler.Calls
  alias Telixir.Client.Handler.Crash
  alias Telixir.Client.Handler.RateLimit
  alias Telixir.MTProto.Redact

  require Logger

  @settle 1_000

  @doc "Starts a chat's worker (under the router's `DynamicSupervisor`)."
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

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

  @impl GenServer
  def handle_continue(continue, state) do
    do_handle_continue(continue, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  defp do_init(%{router: router, key: key, config: config}) do
    state = %{router: router, key: key, config: config, chat: nil, idle: nil, limits: %{}}
    {:ok, state, {:continue, :init_chat}}
  end

  defp do_handle_continue(:init_chat, state) do
    {:noreply, %{state | chat: initial(state)}, settle(state.config)}
  catch
    kind, reason ->
      # The router sees the worker stop normally while busy, and starts the next update anew.
      :ok = Crash.init_chat(state, {kind, reason, __STACKTRACE__})
      {:stop, :normal, state}
  end

  defp do_handle_info({:run, item}, state) do
    :ok = cancel(state.idle)
    {chat, limits} = limited_run(state, item)
    send(state.router, {:done, state.key})
    {:noreply, %{state | chat: chat, idle: nil, limits: limits}, settle(state.config)}
  end

  # Settled: hibernates, with the rest of idle_timeout on a timer.
  defp do_handle_info(:timeout, state),
    do: {:noreply, %{state | idle: idle_timer(state.config)}, :hibernate}

  # Asks; the router answers :stop, or sends the next update.
  defp do_handle_info({:idle, ref}, %{idle: {ref, _timer}} = state) do
    send(state.router, {:idle, state.key, self()})
    {:noreply, %{state | idle: nil}, :hibernate}
  end

  defp do_handle_info({:idle, _stale}, state), do: {:noreply, state, :hibernate}

  defp do_handle_info(:stop, state), do: {:stop, :normal, state}

  # Past its sender's :rate_limit, a message or press goes to handle_limited/2, or nowhere.
  defp limited_run(%{config: %{rate_limit: {_count, _ms} = limit}} = state, item) do
    with {:ok, sender} <- RateLimit.sender(item),
         :limited <- RateLimit.check(state.limits, sender, limit, RateLimit.now()) do
      {over_limit(state, item), state.limits}
    else
      {:ok, limits} -> {run(%{state | limits: limits}, item), limits}
      :none -> {run(state, item), state.limits}
    end
  end

  defp limited_run(state, item), do: {run(state, item), state.limits}

  defp over_limit(
         %{config: %{wants: %{limited: true}}} = state,
         {kind, update, entities, self_id}
       ),
       do: run(state, {:limited, {kind, update}, entities, self_id})

  defp over_limit(state, _item), do: state.chat

  defp settle(%{idle_timeout: idle}), do: min(@settle, idle)

  defp idle_timer(%{idle_timeout: :infinity}), do: nil

  defp idle_timer(%{idle_timeout: idle}) do
    ref = make_ref()
    {ref, Process.send_after(self(), {:idle, ref}, max(idle - @settle, 0))}
  end

  defp cancel(nil), do: :ok

  defp cancel({_ref, timer}) do
    _left = Process.cancel_timer(timer, async: true, info: false)
    :ok
  end

  defp run(state, {kind, update, entities, self_id} = item) do
    case Calls.call(state, kind, update, entities, self_id) do
      {:state, chat} -> chat
      :ok -> state.chat
      {:ok, _result} -> state.chat
      {:error, %Telixir.Error{type: type}} -> failed(state, item, type)
      other -> unexpected(state, item, other)
    end
  catch
    kind, reason -> crashed(state, item, {kind, reason, __STACKTRACE__})
  end

  defp initial(%{config: config, key: key}) do
    if function_exported?(config.module, :init_chat, 2),
      do: config.module.init_chat(key, config.arg),
      else: config.arg
  end

  defp unexpected(state, item, _other) do
    Logger.warning(
      "Telixir.Handler #{inspect(state.config.module)}: a callback for #{type(item)} in " <>
        "#{Crash.chat(state.config, state.key)} returned something other than " <>
        "{:state, new_state}, :ok, " <>
        "{:ok, _} or {:error, %Telixir.Error{}}; the chat's state is kept"
    )

    state.chat
  end

  # Only the error's type: its message can quote what was sent.
  defp failed(state, item, type) do
    Logger.warning(
      "Telixir.Handler #{inspect(state.config.module)}: a callback for #{type(item)} in " <>
        "#{Crash.chat(state.config, state.key)} returned " <>
        "{:error, %Telixir.Error{type: #{inspect(type)}}}; " <>
        "the chat's state is kept"
    )

    state.chat
  end

  defp crashed(state, item, caught) do
    :ok = Crash.update(state, callback(item), type(item), caught)
    initial(state)
  end

  defp callback({:limited, _update, _entities, _self_id}), do: :handle_limited
  defp callback({:message, _update, _entities, _self_id}), do: :handle_message
  defp callback({:edit, _update, _entities, _self_id}), do: :handle_edit
  defp callback({:delete, _update, _entities, _self_id}), do: :handle_delete
  defp callback({:callback, _update, _entities, _self_id}), do: :handle_callback
  defp callback({:member, _update, _entities, _self_id}), do: :handle_member
  defp callback({:other, _update, _entities, _self_id}), do: :handle_update

  defp type({:limited, {_kind, %{_: name}}, _entities, _self_id}), do: name
  defp type({_kind, %{_: name}, _entities, _self_id}), do: name
end
