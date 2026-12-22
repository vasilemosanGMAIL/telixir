defmodule Telixir.Client.Updates do
  # Telixir.MTProto.Redact (the crash-report redaction every process holding personal data uses, a
  # leaf module with no dependencies of its own) makes the 11th: splitting this module to stay
  # under 10 would only hide it.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  One account's updates engine ([spec](https://core.telegram.org/api/updates)): it receives
  every `Updates` object (pushed by the server, or returned by a request), keeps the common
  `pts`, `qts` and `seq` sequences and each channel's `pts` in order with
  `Telixir.Client.Updates.Sync`, and delivers each update once, in order, to the subscribers
  (`Telixir.subscribe/1`) as `{:telixir_update, name, update, %{users: users, chats: chats}}`.

  Gaps wait 500 ms for late updates, then `updates.getDifference` (or
  `updates.getChannelDifference` for a channel) fills them; so do `updatesTooLong`, a new
  server session, 15 minutes without updates, and every start of a logged-in client.
  `updateChannelTooLong` fetches that channel's difference at once. A channel whose difference
  can't be fetched (left, banned, no access hash) is dropped: what waited is delivered as it
  is, and its next update starts it again.

  The engine never waits on the network: `Telixir.Client.Updates.Fetcher` runs those requests in
  tasks (up to four channels at once) and retries failures with backoff, or after the
  server's `FLOOD_WAIT`. While one runs, incoming updates are held in order and applied when
  it's done, so the ones the difference already brought are dropped as duplicates. That queue
  is capped (`Telixir.Client.Updates.Held`): past 10,000 updates, users and chats, they're dropped
  for one more difference, which brings them back.

  Updates are held too from a login until `updates.getState` says where the account stands. It
  may already count them, so the sequences start before the earliest one
  (`Telixir.Client.Updates.Early`), and each is delivered once.

  Subscribers live in `Telixir.Client.Subscribers`, not in the engine: they can subscribe before the
  client starts, and keep their subscription when the engine restarts.

  The engine also owns the account's peer cache (`Telixir.Client.Peers`), filled from the users and
  chats of every update and difference, and emptied on logout.

  Where the sequences stand (with the followed channels' access hashes) is saved in the
  client's storage at most every 5 seconds (without waiting for the write) and when the
  engine stops or crashes (`terminate/2`, which writes through the client). If the client
  crashed first, or the engine is killed outright (with the node, say), the updates of those
  last seconds can be delivered again after the restart (at least once); otherwise each
  update is delivered exactly once.

  It runs next to `Telixir.Client.Client` under `Telixir.Client.Account`. The client only casts to it, so
  the engine can call the client without risking a deadlock.
  """

  use GenServer

  alias Telixir.Client.Client
  alias Telixir.Client.Lookup
  alias Telixir.Client.Peers
  alias Telixir.Client.Requests
  alias Telixir.Client.Subscribers
  alias Telixir.Client.Updates.Early
  alias Telixir.Client.Updates.Fetcher
  alias Telixir.Client.Updates.Held
  alias Telixir.Client.Updates.Sync
  alias Telixir.MTProto.Redact
  alias Telixir.TL.Api

  @gap_wait 500
  @idle 15 * 60 * 1000
  @save_every 5_000
  # Changed peers are saved at most this often (they also go when the engine stops).
  @peers_every 30_000
  # Messages per updates.getChannelDifference (the limit for user accounts).
  @channel_limit 100

  @doc "Starts the engine of client `name` (under `Telixir.Client.Account`)."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(name) do
    opts = [name: Lookup.updates_via(name), hibernate_after: 15_000]
    GenServer.start_link(__MODULE__, name, opts)
  end

  @doc """
  Waits until the engine of client `name` knows where the account's updates stand: before
  that, pushed updates are held, and delivered once it does. For `Telixir.Test.Fake`, which
  pushes updates as soon as a test asks. The engine answers when it gets there, so there's
  no polling. `:not_running` when the client has no engine (yet), `:timeout` after `timeout`.
  """
  @spec await_synced(term(), timeout()) :: :ok | :not_running | :timeout
  def await_synced(name, timeout \\ 5_000) do
    engine = Lookup.updates_via(name)
    GenServer.call(engine, {:await_synced, until(timeout)}, timeout)
  catch
    :exit, {:timeout, _call} -> :timeout
    :exit, _not_running -> :not_running
  end

  # Each waiter keeps until when its caller waits: the ones that gave up are dropped as new
  # ones come, so a client that never syncs (logged out) doesn't collect them.
  @impl GenServer
  def handle_call({:await_synced, until}, from, %{sync: nil} = state) do
    now = System.monotonic_time(:millisecond)
    waiting = for {_from, left} = waiter <- state.sync_waiters, waits?(left, now), do: waiter
    {:noreply, %{state | sync_waiters: [{from, until} | waiting]}}
  end

  def handle_call({:await_synced, _until}, _from, state), do: {:reply, :ok, state}

  defp until(:infinity), do: :infinity
  defp until(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp waits?(:infinity, _now), do: true
  defp waits?(until, now), do: until > now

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
    answer_waiters(do_handle_info(message, state))
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_cast(message, state) do
    answer_waiters(do_handle_cast(message, state))
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_continue(continue, state) do
    answer_waiters(do_handle_continue(continue, state))
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  # Callers of await_synced/2, once synced. Otherwise one failed match per message.
  defp answer_waiters({:noreply, %{sync_waiters: [_waiter | _more], sync: sync} = state})
       when sync != nil,
       do: {:noreply, synced(state)}

  defp answer_waiters(result), do: result

  defp synced(state) do
    Enum.each(state.sync_waiters, fn {from, _until} -> GenServer.reply(from, :ok) end)
    %{state | sync_waiters: []}
  end

  defp do_init(name) do
    # So terminate/2 runs on shutdown and saves where the sequences stand, and a crashed
    # request task doesn't take the engine with it.
    Process.flag(:trap_exit, true)
    # Pushed updates can arrive faster than a difference is fetched.
    Process.flag(:message_queue_data, :off_heap)
    peers = Peers.new()
    # Before the table is published, so no caller sees it without the saved peers. Saved peers
    # belong to the logged-in account: the client clears them on logout.
    :ok = load_peers(name, peers)
    :ok = Lookup.publish_peers(name, peers)

    state = %{
      name: name,
      peers: peers,
      user_id: nil,
      sync: nil,
      sync_waiters: [],
      saved: nil,
      fetcher: Fetcher.new(),
      held: Held.new(),
      early: Early.new(),
      gap_timer: nil,
      idle_timer: nil,
      active_at: 0,
      save_timer: nil,
      peers_timer: nil
    }

    {:ok, state, {:continue, :start}}
  end

  defp do_handle_continue(:start, state), do: {:noreply, start(state)}

  # Before the engine knows where updates stand. One that doesn't decode has no position to
  # start from; if the server's state counts it, Early.behind?/2 has it fetched.
  defp do_handle_cast({:bytes, body}, %{sync: nil} = state) do
    case Api.decode(body) do
      {:ok, object} -> {:noreply, early(state, object)}
      {:error, _reason} -> {:noreply, state}
    end
  end

  defp do_handle_cast({:bytes, body}, state) do
    case Api.decode(body) do
      {:ok, object} -> {:noreply, arrived(state, {:object, object})}
      # An update that doesn't decode is lost to us; the difference brings it back.
      {:error, _reason} -> {:noreply, arrived(state, :lost)}
    end
  end

  # A result comes from the caller's process, so one from before a logout can come after it:
  # it's held only for a known account.
  defp do_handle_cast({:result, _object}, %{sync: nil, user_id: nil} = state),
    do: {:noreply, state}

  defp do_handle_cast({:result, object}, %{sync: nil} = state),
    do: {:noreply, early(state, object)}

  defp do_handle_cast({:result, object}, state), do: {:noreply, arrived(state, {:object, object})}
  defp do_handle_cast(:new_session, %{sync: nil} = state), do: {:noreply, state}
  defp do_handle_cast(:new_session, state), do: {:noreply, arrived(state, :lost)}
  defp do_handle_cast({:authorized, _user_id}, %{sync: nil} = state), do: {:noreply, start(state)}
  defp do_handle_cast({:authorized, _user_id}, state), do: {:noreply, state}

  # Access hashes belong to the account: the next one must not use them. The client clears the
  # saved ones.
  defp do_handle_cast(:logged_out, state) do
    :ok = Peers.clear(state.peers)
    fetcher = Fetcher.cancel(state.fetcher)
    forgotten = %{state | user_id: nil, sync: nil, saved: nil, fetcher: fetcher}
    {:noreply, cancel_timers(%{forgotten | held: Held.new(), early: Early.new()})}
  end

  defp do_handle_info({ref, result}, state) when is_reference(ref) do
    case Fetcher.finished(state.fetcher, ref) do
      {:ok, key, fetcher} ->
        _flushed = Process.demonitor(ref, [:flush])
        {:noreply, answered(%{state | fetcher: fetcher}, key, result)}

      :error ->
        {:noreply, state}
    end
  end

  defp do_handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Fetcher.finished(state.fetcher, ref) do
      {:ok, key, fetcher} ->
        {:noreply, answered(%{state | fetcher: fetcher}, key, {:error, {:crashed, reason}})}

      :error ->
        {:noreply, state}
    end
  end

  defp do_handle_info(:retry_fetches, state) do
    {keys, fetcher} = Fetcher.due(state.fetcher)
    {:noreply, fetch_all(%{state | fetcher: fetcher}, keys)}
  end

  defp do_handle_info(:gap, state) do
    state = %{state | gap_timer: nil}

    if state.sync do
      gaps = Sync.gaps(state.sync)
      :ok = gap_event(state.name, gaps)
      {:noreply, act(state, gaps)}
    else
      {:noreply, state}
    end
  end

  # The timer runs once per quiet period, not once per update: when it fires early (updates
  # came since it started), it waits for what's left.
  defp do_handle_info(:idle, state) do
    left = state.active_at + @idle - now()

    cond do
      left > 0 -> {:noreply, %{state | idle_timer: Process.send_after(self(), :idle, left)}}
      state.sync -> {:noreply, fetch(%{state | idle_timer: nil}, :common)}
      true -> {:noreply, %{state | idle_timer: nil}}
    end
  end

  defp do_handle_info(:save, state), do: {:noreply, save(%{state | save_timer: nil}, :async)}

  # Telixir.Client.Peers says so on the first change since the last save.
  defp do_handle_info(:peers_changed, %{peers_timer: nil} = state) do
    timer = Process.send_after(self(), :save_peers, @peers_every)
    {:noreply, %{state | peers_timer: timer}}
  end

  defp do_handle_info(:peers_changed, state), do: {:noreply, state}

  defp do_handle_info(:save_peers, state) do
    :ok = save_peers(state, :async)
    {:noreply, %{state | peers_timer: nil}}
  end

  defp do_handle_info(_message, state), do: {:noreply, state}

  defp do_terminate(_reason, state) do
    _saved = save(state, :sync)
    save_peers(state, :sync)
  end

  # --- starting: a logged-in client resumes from storage, or from updates.getState ---------

  defp start(state) do
    case Client.user_id(state.name) do
      user_id when is_integer(user_id) ->
        resume(%{state | user_id: user_id}, Client.updates_state(state.name))

      _not_logged_in ->
        state
    end
  end

  defp resume(state, saved) when is_map(saved) do
    sync = Sync.new(saved, state.user_id)
    :ok = Peers.restore_channels(state.peers, saved)

    %{state | sync: sync, saved: saved}
    |> fetch(:common)
    |> idle()
  end

  defp resume(state, _nothing_saved), do: fetch(state, :state)

  # --- incoming updates: applied now, or held while a request runs ---------------------------

  defp arrived(state, item) do
    if Fetcher.busy?(state.fetcher),
      do: %{state | held: Held.push(state.held, item)},
      else: take(state, item)
  end

  # Held until updates.getState is answered. The update of a login can come before the client
  # says who logged in (`user_id: nil`).
  defp early(state, object) do
    if state.user_id != nil or Early.account?(object) do
      held = Held.push(state.held, {:object, object})
      %{state | held: held, early: Early.note(state.early, object)}
    else
      state
    end
  end

  defp take(state, {:object, object}), do: incoming(state, object)
  defp take(state, :lost), do: fetch(state, :common)

  # Applies what was held, in order, until a request starts again. Without a sync (a login's
  # updates.getState failed) it stays held for the next try.
  defp replay(%{sync: nil} = state), do: state

  defp replay(state) do
    with false <- Fetcher.busy?(state.fetcher),
         {item, rest} <- Held.pop(state.held) do
      next = take(%{state | held: rest}, item)
      replay(next)
    else
      _busy_or_empty -> state
    end
  end

  defp incoming(state, object) do
    if unknown_sender?(state.peers, object) do
      fetch(state, :common)
    else
      :ok = Peers.store(state.peers, object)
      state = idle(state)
      followed(state, Sync.handle(state.sync, object))
    end
  end

  # The short forms of a message carry no users: from someone the cache doesn't know yet (a
  # first message from a new contact), nothing could answer them (no access hash). The
  # difference brings the same message with its users, so it's fetched instead.
  defp unknown_sender?(peers, %{_: :updateShortMessage, user_id: id}),
    do: Peers.input_peer(peers, {:user, id}) == :error

  defp unknown_sender?(peers, %{_: :updateShortChatMessage, from_id: id}),
    do: Peers.input_peer(peers, {:user, id}) == :error

  defp unknown_sender?(_peers, _object), do: false

  # Delivers, stores the new sync, and does what it asks (more differences).
  defp followed(state, {deliveries, sync, actions}) do
    deliver(state, deliveries)

    %{state | sync: sync}
    |> act(actions)
    |> gap_timer()
    |> save_timer()
  end

  defp act(state, []), do: state

  # Each action once, in order.
  defp act(state, [action | rest]) do
    later = for other <- rest, other != action, do: other
    next = act_on(action, state)
    act(next, later)
  end

  defp act_on(:difference, state), do: fetch(state, :common)
  defp act_on({:channel_difference, id}, state), do: fetch(state, {:channel, id})

  # --- requests ------------------------------------------------------------------------------

  defp fetch_all(state, []), do: state

  defp fetch_all(state, [key | rest]) do
    next = fetch(state, key)
    fetch_all(next, rest)
  end

  # Starts the request for `key` in a task; nothing to fetch without a sync (logged out).
  defp fetch(%{sync: nil} = state, key) when key != :state, do: state

  defp fetch(state, key) do
    case request(state, key) do
      {:ok, request} ->
        name = state.name
        :ok = difference_event(name, key)
        invoke = fn -> invoke(name, key, request) end
        %{state | fetcher: Fetcher.run(state.fetcher, key, invoke)}

      {:forget, id} ->
        followed(state, Sync.forget_channel(state.sync, id))
    end
  end

  # Updates come through the client, answers don't: one that came before the answer may still
  # be on its way. A call to the client lets it pass first.
  defp invoke(name, :state, request) do
    result = Requests.invoke(name, request)
    _nothing_saved = Client.updates_state(name)
    result
  end

  defp invoke(name, _key, request), do: Requests.invoke(name, request)

  defp request(_state, :state), do: {:ok, %{_: :"updates.getState"}}

  defp request(state, :common) do
    saved = Sync.saved(state.sync)
    {:ok, %{_: :"updates.getDifference", pts: saved.pts, date: saved.date, qts: saved.qts}}
  end

  defp request(state, {:channel, id}) do
    with pts when is_integer(pts) <- Sync.channel_pts(state.sync, id),
         {:ok, channel} <- Peers.input_channel(state.peers, id) do
      {:ok,
       %{
         _: :"updates.getChannelDifference",
         channel: channel,
         filter: %{_: :channelMessagesFilterEmpty},
         pts: pts,
         limit: @channel_limit
       }}
    else
      _no_position_or_hash -> {:forget, id}
    end
  end

  # The first answer: what came before it applies, from where it starts. Still behind the
  # server's state after that, something got lost on the way: the difference has it.
  defp answered(%{sync: nil} = state, :state, {:ok, server} = result) do
    next =
      state
      |> outcome(:state, result)
      |> replay()

    if next.sync != nil and Early.behind?(next.sync, server),
      do: fetch(next, :common),
      else: next
  end

  # A request answered: apply it, start channels that waited for a slot, then what was held.
  defp answered(state, key, result) do
    state
    |> outcome(key, result)
    |> start_ready()
    |> replay()
  end

  defp outcome(%{user_id: user_id, sync: nil} = state, :state, {:ok, server})
       when is_integer(user_id) do
    sync =
      state.early
      |> Early.start(server)
      |> Sync.new(user_id)

    %{state | sync: sync, early: Early.new(), fetcher: Fetcher.succeeded(state.fetcher)}
    |> followed({[], sync, []})
    |> idle()
  end

  # Still logged in: without this answer the engine has no start, so it's asked again.
  defp outcome(%{user_id: user_id, sync: nil} = state, :state, {:error, error})
       when is_integer(user_id),
       do: %{state | fetcher: Fetcher.failed(state.fetcher, :state, error)}

  # Logged out while it ran.
  defp outcome(%{sync: nil} = state, _key, _result), do: state

  defp outcome(state, :common, {:ok, result}) do
    :ok = Peers.store(state.peers, result)
    succeeded = %{state | fetcher: Fetcher.succeeded(state.fetcher)}
    followed(succeeded, Sync.difference(state.sync, result))
  end

  defp outcome(state, {:channel, id}, {:ok, result}) do
    :ok = Peers.store(state.peers, result)
    succeeded = %{state | fetcher: Fetcher.succeeded(state.fetcher)}
    followed(succeeded, Sync.channel_difference(state.sync, id, result))
  end

  # The channel is gone for this account (left, banned, private) or the position is invalid:
  # asking again won't help.
  defp outcome(state, {:channel, id}, {:error, %{code: code}}) when code in [400, 403, 406],
    do: followed(state, Sync.forget_channel(state.sync, id))

  defp outcome(state, key, {:error, error}),
    do: %{state | fetcher: Fetcher.failed(state.fetcher, key, error)}

  defp start_ready(state) do
    {keys, fetcher} = Fetcher.ready(state.fetcher)
    fetch_all(%{state | fetcher: fetcher}, keys)
  end

  # --- delivery and timers -------------------------------------------------------------------

  # `:pts_moved` only keeps the sequence (Telixir.Client.Updates.Kind.with_request/2).
  defp deliver(state, deliveries) do
    # The client's own business too: the addresses it connects to.
    for {%{_: kind} = update, _entities} <- deliveries,
        kind in [:updateConfig, :updateDcOptions] do
      :ok = Client.server_config(state.name, update)
    end

    shown = for {%{_: kind}, _entities} = delivery <- deliveries, kind != :pts_moved, do: delivery
    Subscribers.deliver(state.name, shown)
  end

  # Telixir.Telemetry: a gap still open after @gap_wait, and each difference asked for.
  defp gap_event(_name, []), do: :ok

  defp gap_event(name, gaps) do
    scopes = for gap <- gaps, do: scope(gap)

    :telemetry.execute([:telixir, :updates, :gap], %{count: length(gaps)}, %{
      client: name,
      scopes: scopes
    })
  end

  defp scope(:difference), do: :common
  defp scope({:channel_difference, id}), do: {:channel, id}

  defp difference_event(name, key) do
    :telemetry.execute([:telixir, :updates, :difference], %{system_time: System.system_time()}, %{
      client: name,
      scope: key
    })
  end

  defp gap_timer(%{sync: sync, gap_timer: nil} = state) when sync != nil do
    if Sync.gap?(sync),
      do: %{state | gap_timer: Process.send_after(self(), :gap, @gap_wait)},
      else: state
  end

  defp gap_timer(state), do: state

  defp idle(%{idle_timer: nil} = state),
    do: %{state | idle_timer: Process.send_after(self(), :idle, @idle), active_at: now()}

  defp idle(state) do
    %{state | active_at: now()}
  end

  # Armed after any traffic; saving compares with what was saved, at most every 5 seconds, so
  # an account in many channels doesn't rebuild its saved state per update.
  defp save_timer(%{sync: nil} = state), do: state

  defp save_timer(%{save_timer: nil} = state),
    do: %{state | save_timer: Process.send_after(self(), :save, @save_every)}

  defp save_timer(state), do: state

  # `:async` (the timer) doesn't wait for the storage write; `:sync` (stopping) does.
  defp save(%{sync: nil} = state, _how), do: state

  defp save(state, how) do
    saved = saved_state(state)

    cond do
      saved == state.saved -> state
      how == :async -> saved_async(state, saved)
      Client.save_updates_state(state.name, saved) == :ok -> %{state | saved: saved}
      true -> state
    end
  end

  defp load_peers(name, peers) do
    case Client.load_peers(name) do
      saved when is_list(saved) -> Peers.load(peers, saved)
      {:error, _not_running} -> :ok
    end
  end

  # `:async` (the timer) doesn't wait for the storage write; `:sync` (stopping) does.
  defp save_peers(%{user_id: nil}, _how), do: :ok

  defp save_peers(state, how) do
    case Peers.take_changed(state.peers) do
      [] -> :ok
      changed when how == :async -> Client.put_peers(state.name, changed)
      changed -> best_effort(Client.save_peers(state.name, changed))
    end
  end

  # When the client is already gone the peers stay unsaved; they come back with updates.
  defp best_effort(:ok), do: :ok
  defp best_effort({:error, _not_running}), do: :ok

  # With the followed channels' access hashes: without them, a channel can't be caught up after
  # a restart until one of its updates brings the hash again.
  defp saved_state(state) do
    saved = Sync.saved(state.sync)
    Peers.with_channel_hashes(state.peers, saved)
  end

  defp saved_async(state, saved) do
    :ok = Client.put_updates_state(state.name, saved)
    %{state | saved: saved}
  end

  defp cancel_timers(state) do
    timers = [state.gap_timer, state.idle_timer, state.save_timer]
    _cancelled = for timer <- timers, timer != nil, do: Process.cancel_timer(timer)
    %{state | gap_timer: nil, idle_timer: nil, save_timer: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
