defmodule Telixir.Client.Client do
  # Telixir.MTProto.Redact (the crash-report redaction every process holding personal data uses, a
  # leaf module with no dependencies of its own) makes the 11th: splitting this module to stay
  # under 10 would only hide it.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  One account: owns its `Telixir.MTProto.Session`, sends `initConnection` on it, keeps the storage up
  to date, moves to another DC when the server says so, and notices being logged out.

  Requests don't go through this process. Once the session is ready, it's published as the
  client's value in `Telixir.Client.Registry`, and `Telixir.invoke/3` reads it and calls the session
  directly. Until then (and while switching DC), callers wait in `session/2`.
  """

  use GenServer

  alias Telixir.Client.Config
  alias Telixir.Client.Connection
  alias Telixir.Client.Lookup
  alias Telixir.Client.PeerSaver
  alias Telixir.Client.PeerStore
  alias Telixir.Client.Saving
  alias Telixir.Client.ServerConfig
  alias Telixir.Client.Waiting
  alias Telixir.MTProto.Redact
  alias Telixir.MTProto.Session

  require Logger

  # A DC session for files closes after 5 minutes without a request.
  @dc_idle 300_000
  @dc_idle_check 60_000

  @doc """
  Starts the client for `Telixir.Client.Config` options. They're checked here, in the caller, so the
  process only ever holds the config struct, whose `inspect/1` hides the secrets.
  """
  @spec start_link(keyword() | Config.t()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    config = Config.new!(opts)
    start_link(config)
  end

  # Idle accounts shrink to a few hundred bytes; there may be thousands of them.
  def start_link(%Config{name: name} = config),
    do: GenServer.start_link(__MODULE__, config, name: Lookup.via(name), hibernate_after: 15_000)

  @doc "The ready session of `client`, waiting for it if it's still connecting."
  @spec session(term(), timeout()) :: {:ok, Lookup.entry()} | {:error, Telixir.Error.t()}
  def session(client, timeout) do
    case Lookup.lookup(client) do
      {:ok, _pid, %{session: _session} = entry} -> {:ok, entry}
      {:ok, pid, nil} -> Lookup.call_pid(pid, {:await, deadline(timeout)}, timeout)
      :error -> Lookup.not_started(client)
    end
  end

  @doc "Moves the client to DC `dc_id` (after a `*_MIGRATE_X` error) and waits until it's ready."
  @spec migrate(term(), pos_integer(), timeout()) ::
          {:ok, Lookup.entry()} | {:error, Telixir.Error.t()}
  def migrate(client, dc_id, timeout),
    do: Lookup.call(client, {:migrate, dc_id, deadline(timeout)}, timeout)

  @doc "Sends `initConnection` again (after `CONNECTION_NOT_INITED`) and waits until it's done."
  @spec reinit(term(), timeout()) :: {:ok, Lookup.entry()} | {:error, Telixir.Error.t()}
  def reinit(client, timeout), do: Lookup.call(client, {:reinit, deadline(timeout)}, timeout)

  @doc "Records (and saves) the logged-in user."
  @spec authorized(term(), Telixir.User.t()) :: :ok | {:error, Telixir.Error.t()}
  def authorized(client, %Telixir.User{id: id}), do: Lookup.call(client, {:authorized, id}, 5_000)

  @doc "The logged-in user's id, or `nil` (not logged in, or the client isn't there)."
  @spec self_id(term()) :: integer() | nil
  def self_id(client) do
    case user_id(client) do
      id when is_integer(id) -> id
      _none -> nil
    end
  end

  @doc "Records (and saves) that the account was logged out (revoked key, `auth.logOut`, ...)."
  @spec logged_out(term(), atom()) :: :ok | {:error, Telixir.Error.t()}
  def logged_out(client, reason), do: Lookup.call(client, {:logged_out, reason}, 5_000)

  @doc "The logged-in user's id, or `nil` (or an error when the client isn't running)."
  @spec user_id(term()) :: integer() | nil | {:error, Telixir.Error.t()}
  def user_id(client) do
    # Read from the published entry, without a call: senders ask on every send. One lookup:
    # the router asks on every update until the id is known.
    case Lookup.lookup(client) do
      {:ok, _pid, %{user_id: id}} -> id
      {:ok, pid, _connecting} -> Lookup.call_pid(pid, :user_id, 5_000)
      :error -> Lookup.not_started(client)
    end
  end

  @doc """
  The data a logged-in client keeps in its storage (`Telixir.Storage.Data`), for
  `Telixir.Session.export/2`; `:unauthorized` before login.
  """
  @spec session_data(term()) :: {:ok, Telixir.Storage.Data.t()} | {:error, Telixir.Error.t()}
  def session_data(client), do: Lookup.call(client, :session_data, 5_000)

  @doc "Where the updates engine left off (`Telixir.Storage.Data` `updates`), or `nil`."
  @spec updates_state(term()) :: Connection.updates_state() | nil | {:error, Telixir.Error.t()}
  def updates_state(client), do: Lookup.call(client, :updates_state, 5_000)

  @doc "Saves where the updates engine stands (called by `Telixir.Client.Updates`)."
  @spec save_updates_state(term(), Connection.updates_state()) ::
          :ok | {:error, Telixir.Error.t()}
  def save_updates_state(client, saved),
    do: Lookup.call(client, {:save_updates_state, saved}, 5_000)

  @doc """
  Saves where the updates engine stands without waiting for the storage write (the engine's
  periodic save). Dropped when the client isn't running.
  """
  @spec put_updates_state(term(), Connection.updates_state()) :: :ok
  def put_updates_state(client, saved) do
    client
    |> Lookup.via()
    |> GenServer.cast({:save_updates_state, saved})
  end

  @doc "The peers the storage saved (`Telixir.Storage`), or `[]`."
  @spec load_peers(term()) :: PeerStore.peers() | {:error, Telixir.Error.t()}
  def load_peers(client), do: Lookup.call(client, :load_peers, 5_000)

  @doc "Saves changed peers and waits for the write (the updates engine, when it stops)."
  @spec save_peers(term(), PeerStore.peers()) :: :ok | {:error, Telixir.Error.t()}
  def save_peers(client, peers), do: Lookup.call(client, {:put_peers, peers}, 5_000)

  @doc "Saves changed peers without waiting (the engine's periodic save)."
  @spec put_peers(term(), PeerStore.peers()) :: :ok
  def put_peers(client, peers) do
    client
    |> Lookup.via()
    |> GenServer.cast({:put_peers, peers})
  end

  @doc """
  The file session for DC `dc_id`, started on first use, with whether the account's login was
  imported on it yet (`Telixir.Client.DcSession` does the importing, from the caller's process).
  For the home DC that's its media session once logged in, and `:home` (the main session,
  `Telixir.invoke/3`) before.
  """
  @spec dc_session(term(), pos_integer(), timeout()) ::
          {:ok, :home | Connection.dc_session()} | {:error, Telixir.Error.t()}
  def dc_session(client, dc_id, timeout), do: Lookup.call(client, {:dc_session, dc_id}, timeout)

  @doc """
  The session for CDN DC `dc_id`, started on first use (`Telixir.Client.Connection.start_cdn_session/4`).
  Starting one needs the DC's RSA keys from `help.getCdnConfig`, which the caller fetches:
  with `keys` `nil` and no session running, the answer is `{:error, :needs_keys}`.
  """
  @spec cdn_session(term(), pos_integer(), [Telixir.MTProto.Crypto.RSA.t()] | nil, timeout()) ::
          {:ok, Connection.dc_session()} | {:error, :needs_keys | Telixir.Error.t()}
  def cdn_session(client, dc_id, keys, timeout),
    do: Lookup.call(client, {:cdn_session, dc_id, keys}, timeout)

  @doc """
  Keeps `user` as what `Telixir.me/2` returns, in the client's published entry (only the client
  itself can change it).
  """
  @spec keep_me(term(), Telixir.User.t()) :: :ok | {:error, Telixir.Error.t()}
  def keep_me(client, %Telixir.User{} = user), do: Lookup.call(client, {:keep_me, user}, 5_000)

  @doc "Records that DC `dc_id`'s session is in use (a transfer), so it isn't closed as idle."
  @spec dc_used(term(), pos_integer()) :: :ok
  def dc_used(client, dc_id) do
    client
    |> Lookup.via()
    |> GenServer.cast({:dc_used, dc_id})
  end

  @doc "Records that the account's login was imported on the DC `dc_id` session `session`."
  @spec dc_imported(term(), pos_integer(), pid()) :: :ok
  def dc_imported(client, dc_id, session) do
    client
    |> Lookup.via()
    |> GenServer.cast({:dc_imported, dc_id, session})
  end

  @doc """
  Hands over an `updateConfig` or `updateDcOptions` (from `Telixir.Client.Updates`, which decodes
  the updates).
  """
  @spec server_config(term(), map()) :: :ok
  def server_config(client, update) do
    client
    |> Lookup.via()
    |> GenServer.cast({:server_config, update})
  end

  @doc "The client's config (holds the API hash: don't log it)."
  @spec config(term()) :: Config.t() | {:error, Telixir.Error.t()}
  def config(client), do: Lookup.call(client, :config, 5_000)

  @doc """
  Sends the caller `{:telixir_login_token, ref}` whenever an `updateLoginToken` arrives (a QR login
  code was scanned), until `unwatch_login_token/2` or the caller exits.

  It works before login too, when the updates engine (`Telixir.Client.Updates`) isn't running yet:
  while someone is watching, the client checks incoming updates for that constructor.
  """
  @spec watch_login_token(term()) :: {:ok, reference()} | {:error, Telixir.Error.t()}
  def watch_login_token(client), do: Lookup.call(client, :watch_login_token, 5_000)

  @doc "Stops `watch_login_token/1` notifications."
  @spec unwatch_login_token(term(), reference()) :: :ok | {:error, Telixir.Error.t()}
  def unwatch_login_token(client, ref),
    do: Lookup.call(client, {:unwatch_login_token, ref}, 5_000)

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
  def handle_cast(message, state) do
    do_handle_cast(message, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_continue(continue, state) do
    do_handle_continue(continue, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  @impl GenServer
  def handle_call(request, from, state) do
    do_handle_call(request, from, state)
  catch
    kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
  end

  defp do_init(%Config{} = config) do
    {module, storage_opts} = config.storage

    with {:ok, storage} <- module.init(storage_opts),
         {:ok, saved} <- module.load(storage) do
      data = Connection.upgrade(saved) || Connection.new_data(config)

      state = %{
        config: config,
        storage: {module, storage},
        data: data,
        session: nil,
        waiting: %{},
        login_watchers: %{},
        init: nil,
        tl_config: nil,
        refresh: %ServerConfig{},
        dc_sessions: %{},
        peer_saver: PeerSaver.new()
      }

      {:ok, state, {:continue, :connect}}
    else
      {:error, reason} -> {:stop, {:storage, reason}}
    end
  end

  defp do_handle_continue(:connect, state), do: {:noreply, Connection.connect(state)}

  defp do_handle_call({:await, deadline}, from, state), do: Connection.wait(state, from, deadline)

  defp do_handle_call({:reinit, deadline}, from, state) do
    state
    |> Connection.unpublish()
    |> Connection.init_connection()
    |> Connection.wait(from, deadline)
  end

  defp do_handle_call(:watch_login_token, {pid, _tag}, state) do
    {ref, next} = Waiting.watch_login_token(state, pid)
    {:reply, {:ok, ref}, next}
  end

  defp do_handle_call({:unwatch_login_token, ref}, _from, state),
    do: {:reply, :ok, Waiting.unwatch_login_token(state, ref)}

  defp do_handle_call(:user_id, _from, state), do: {:reply, state.data.user_id, state}

  defp do_handle_call(:session_data, _from, %{data: %{user_id: nil}} = state),
    do: {:reply, {:error, Telixir.Error.new(:unauthorized, "the client isn't logged in")}, state}

  defp do_handle_call(:session_data, _from, state), do: {:reply, {:ok, state.data}, state}

  defp do_handle_call({:keep_me, user}, _from, state),
    do: {:reply, Lookup.put_me(state.config.name, user), state}

  defp do_handle_call(:updates_state, _from, state), do: {:reply, state.data.updates, state}

  # A save that was already on its way when the account logged out must not bring the old
  # account's position back.
  defp do_handle_call({:save_updates_state, _saved}, _from, %{data: %{user_id: nil}} = state),
    do: {:reply, :ok, state}

  defp do_handle_call({:save_updates_state, saved}, _from, state),
    do: {:reply, :ok, Saving.save(state, %{state.data | updates: saved})}

  defp do_handle_call(:config, _from, state), do: {:reply, state.config, state}

  # Before login, the home DC's files use the main session (Telixir.Client.DcSession).
  defp do_handle_call({:dc_session, dc_id}, _from, %{data: %{dc: dc_id, user_id: nil}} = state),
    do: {:reply, {:ok, :home}, state}

  # Another DC's files need the account's login carried there: no session before login.
  defp do_handle_call({:dc_session, _dc_id}, _from, %{data: %{user_id: nil}} = state) do
    message = "the client isn't logged in: files on other DCs need its login"
    {:reply, {:error, Telixir.Error.new(:unauthorized, message)}, state}
  end

  defp do_handle_call({:dc_session, dc_id}, _from, state) do
    case Map.fetch(state.dc_sessions, dc_id) do
      {:ok, entry} ->
        used = %{entry | used: System.monotonic_time(:millisecond)}
        {:reply, {:ok, used}, put_in(state.dc_sessions[dc_id], used)}

      :error ->
        start_dc_session(state, dc_id)
    end
  end

  defp do_handle_call({:cdn_session, dc_id, keys}, _from, state) do
    case {Map.fetch(state.dc_sessions, dc_id), keys} do
      {{:ok, %{cdn?: true} = entry}, _keys} ->
        used = %{entry | used: System.monotonic_time(:millisecond)}
        {:reply, {:ok, used}, put_in(state.dc_sessions[dc_id], used)}

      {{:ok, _not_cdn}, _keys} ->
        message = "DC #{dc_id} isn't a CDN DC"
        {:reply, {:error, Telixir.Error.new(:protocol, message)}, state}

      {:error, nil} ->
        {:reply, {:error, :needs_keys}, state}

      {:error, keys} ->
        start_cdn_session(state, dc_id, keys)
    end
  end

  # A storage that fails here is logged: the peer cache is only a cache
  # (Telixir.Client.PeerStore).
  defp do_handle_call(:load_peers, _from, state),
    do: {:reply, PeerStore.load(state.storage), state}

  # Peers on their way when the account logged out belong to the old account.
  defp do_handle_call({:put_peers, _peers}, _from, %{data: %{user_id: nil}} = state),
    do: {:reply, :ok, state}

  defp do_handle_call({:put_peers, peers}, from, state),
    do: {:noreply, save_peers_async(state, peers, from)}

  defp do_handle_call({:authorized, user_id}, _from, state) do
    # Where the updates engine stood belongs to the account it was saved for.
    updates = if state.data.user_id == user_id, do: state.data.updates
    next = Saving.save(state, %{state.data | user_id: user_id, updates: updates})
    :ok = Lookup.put_user_id(state.config.name, user_id)
    :ok = Lookup.notify_updates(state.config.name, {:authorized, user_id})
    {:reply, :ok, next}
  end

  # Requests that were in flight at logout fail with 401 too: report the logout once.
  defp do_handle_call({:logged_out, _reason}, _from, %{data: %{user_id: nil}} = state),
    do: {:reply, :ok, state}

  defp do_handle_call({:logged_out, reason}, _from, state) do
    notify(state, {:logged_out, reason})
    :ok = Lookup.notify_updates(state.config.name, :logged_out)
    # A save still running would write the old account's peers back after the clear.
    drained = %{state | peer_saver: PeerSaver.drain(state.peer_saver)}
    :ok = PeerStore.clear(state.storage)
    :ok = Lookup.put_user_id(state.config.name, nil)
    # Before log_out/2 returns, not when the engine gets to its message: the access hashes
    # belong to the account that just left.
    :ok = Lookup.clear_peers(state.config.name)
    # The login imported on other DCs ends too: their sessions log out there and stop, and
    # their keys are deleted, so no saved key acts as the account anywhere.
    :ok = end_dc_sessions(state.dc_sessions)
    home_key = Map.take(state.data.auth_keys, [state.data.dc])
    data = %{state.data | user_id: nil, updates: nil, auth_keys: home_key}
    saved = Saving.save(drained, data)
    {:reply, :ok, %{saved | dc_sessions: %{}}}
  end

  defp do_handle_call({:migrate, dc_id, deadline}, from, %{data: %{dc: dc_id}} = state),
    do: Connection.wait(state, from, deadline)

  defp do_handle_call({:migrate, dc_id, deadline}, from, state) do
    case Connection.address(state, dc_id) do
      {:ok, address} ->
        move_and_wait(state, address, from, deadline)

      :error ->
        {:reply, {:error, Telixir.Error.new(:protocol, "no address for DC #{dc_id}")}, state}
    end
  end

  # A save that was already on its way when the account logged out must not bring the old
  # account's position back.
  defp do_handle_cast({:save_updates_state, _saved}, %{data: %{user_id: nil}} = state),
    do: {:noreply, state}

  # The periodic save, every 5 s while updates come in: no fsync
  # (Telixir.Storage.save_progress/2).
  defp do_handle_cast({:save_updates_state, saved}, state),
    do: {:noreply, Saving.save_progress(state, %{state.data | updates: saved})}

  defp do_handle_cast({:put_peers, _peers}, %{data: %{user_id: nil}} = state),
    do: {:noreply, state}

  defp do_handle_cast({:dc_used, dc_id}, state) do
    case state.dc_sessions do
      %{^dc_id => entry} ->
        used = %{entry | used: System.monotonic_time(:millisecond)}
        {:noreply, put_in(state.dc_sessions[dc_id], used)}

      _closed ->
        {:noreply, state}
    end
  end

  defp do_handle_cast({:server_config, %{_: :updateDcOptions, dc_options: options}}, state),
    do: {:noreply, ServerConfig.changed(state, options)}

  defp do_handle_cast({:server_config, %{_: :updateConfig}}, state),
    do: {:noreply, ServerConfig.changed(state)}

  # Only for the session it was imported on: a replaced one needs its own import.
  defp do_handle_cast({:dc_imported, dc_id, session}, state) do
    case state.dc_sessions do
      %{^dc_id => %{session: ^session}} ->
        {:noreply, put_in(state.dc_sessions[dc_id].imported?, true)}

      _other ->
        {:noreply, state}
    end
  end

  defp do_handle_cast({:put_peers, peers}, state),
    do: {:noreply, save_peers_async(state, peers, nil)}

  defp do_handle_info({ref, result}, %{init: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, initialized(%{state | init: nil}, result)}
  end

  defp do_handle_info({ref, result}, %{refresh: %{task: ref}} = state) when ref != nil do
    Process.demonitor(ref, [:flush])
    {:noreply, ServerConfig.answered(state, result)}
  end

  defp do_handle_info(:refresh_config, state), do: {:noreply, ServerConfig.ask(state)}

  defp do_handle_info({:wait_expired, ref}, state), do: {:noreply, Waiting.remove(state, ref)}

  defp do_handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case PeerSaver.done(state.peer_saver, state.storage, ref) do
      {:ok, saver} -> {:noreply, %{state | peer_saver: saver}}
      :error -> {:noreply, Waiting.remove(state, ref)}
    end
  end

  defp do_handle_info(:init, state), do: {:noreply, Connection.init_connection(state)}

  # A new key needs initConnection again; the first request on it gets CONNECTION_NOT_INITED,
  # and Telixir.invoke/3 asks for reinit/2. Re-initialising here instead would race with the
  # init request that is already waiting for this very key.
  defp do_handle_info(
         {:telixir_mtproto, session, {:auth_key, result}},
         %{session: session} = state
       ) do
    next = put_in(state.data.auth_keys[state.data.dc], result)
    {:noreply, Saving.save(next, next.data)}
  end

  # A new key on a DC session: saved like the home one's, and the login must be imported on
  # it again. Never over the home DC's key (a session left from before a move), and a CDN
  # DC's key isn't saved at all (Telixir.Client.Connection.start_cdn_session/4).
  defp do_handle_info({:telixir_mtproto, session, {:auth_key, result}}, state) do
    case dc_of(state, session) do
      dc_id when dc_id in [nil, state.data.dc] ->
        {:noreply, state}

      {:cdn, _dc_id} ->
        {:noreply, state}

      dc_id ->
        keyed = put_in(state.data.auth_keys[dc_id], result)
        next = put_in(keyed.dc_sessions[dc_id].imported?, false)
        {:noreply, Saving.save(next, next.data)}
    end
  end

  # DC sessions not asked for in @dc_idle ms are closed: their keys stay saved for next time.
  defp do_handle_info(:dc_idle, state) do
    now = System.monotonic_time(:millisecond)

    {idle, busy} =
      Map.split_with(state.dc_sessions, fn {_dc, entry} -> now - entry.used >= @dc_idle end)

    for {_dc_id, %{session: session}} <- idle, do: Connection.stop_dc_session(session)
    _next = if busy != %{}, do: Process.send_after(self(), :dc_idle, @dc_idle_check)
    {:noreply, %{state | dc_sessions: busy}}
  end

  # The server says it doesn't know the auth key (transport error -404). That error isn't
  # authenticated: anyone on the path can send it. A key no account uses yet is replaced; a
  # logged-in one is kept, so a forged -404 costs a reconnect, not the login.
  #
  # A key the server really lost (the login ended elsewhere) isn't logged out automatically
  # either: that's what a forged -404 would get. Calls time out, reconnects slow down to one
  # every 30 s, and the warning (once per run of -404s) says to log in again.
  defp do_handle_info(
         {:telixir_mtproto, session, {:auth_key_unknown, key_id, streak}},
         %{session: session} = state
       ) do
    cond do
      is_nil(state.data.user_id) -> :ok = Session.forget_key(session, key_id)
      streak == 1 -> warn_unknown_key(state)
      true -> :ok
    end

    {:noreply, state}
  end

  # Only the home session's updates and new sessions are the account's: a session for files
  # on another DC has none to give.
  defp do_handle_info({:telixir_mtproto, session, {:update, _body}}, %{session: home} = state)
       when session != home,
       do: {:noreply, state}

  defp do_handle_info({:telixir_mtproto, session, :new_session}, %{session: home} = state)
       when session != home,
       do: {:noreply, state}

  defp do_handle_info({:telixir_mtproto, _session, {:update, body}}, state) do
    :ok = Waiting.login_token_update(state, body)
    :ok = Lookup.notify_updates(state.config.name, {:bytes, body})
    {:noreply, state}
  end

  defp do_handle_info({:telixir_mtproto, _session, :new_session}, state) do
    :ok = Lookup.notify_updates(state.config.name, :new_session)
    {:noreply, state}
  end

  # The session reconnects by itself, with a backoff: this only reports it (Telixir.Telemetry).
  defp do_handle_info({:telixir_mtproto, session, {:disconnected, reason}}, state) do
    dc = if session == state.session, do: state.data.dc, else: dc_id(dc_of(state, session))
    meta = %{client: state.config.name, dc: dc, reason: reason_tag(reason)}

    :ok =
      :telemetry.execute(
        [:telixir, :connection, :down],
        %{system_time: System.system_time()},
        meta
      )

    {:noreply, state}
  end

  defp do_handle_info({:telixir_mtproto, _session, _event}, state), do: {:noreply, state}
  defp do_handle_info(_message, state), do: {:noreply, state}

  # The addresses first: they're in place when callers waiting for the session get it.
  defp initialized(state, {:ok, config} = result) do
    state
    |> ServerConfig.taken(config)
    |> Connection.initialized(result)
  end

  defp initialized(state, {:error, _error} = result), do: Connection.initialized(state, result)

  defp move_and_wait(state, address, from, deadline) do
    moved = Connection.move(state, address)
    saved = Saving.save(moved, moved.data)
    Connection.wait(saved, from, deadline)
  end

  defp start_dc_session(state, dc_id) do
    case Connection.address(state, dc_id) do
      {:ok, address} ->
        :ok = idle_checks(state)
        now = System.monotonic_time(:millisecond)
        {next, entry} = Connection.start_dc_session(state, address, now)
        {:reply, {:ok, entry}, next}

      :error ->
        {:reply, {:error, Telixir.Error.new(:protocol, "no address for DC #{dc_id}")}, state}
    end
  end

  defp start_cdn_session(state, dc_id, keys) do
    now = System.monotonic_time(:millisecond)

    case Connection.start_cdn_session(state, dc_id, keys, now) do
      {:ok, next, entry} ->
        :ok = idle_checks(state)
        {:reply, {:ok, entry}, next}

      :error ->
        {:reply, {:error, Telixir.Error.new(:protocol, "no address for CDN DC #{dc_id}")}, state}
    end
  end

  # The first DC session starts the idle checks; they stop with the last one.
  defp idle_checks(%{dc_sessions: sessions}) when sessions == %{} do
    _timer = Process.send_after(self(), :dc_idle, @dc_idle_check)
    :ok
  end

  defp idle_checks(_state), do: :ok

  # Best effort, from tasks: the client doesn't wait, and a DC that doesn't answer in 5 s is
  # just stopped (its key is deleted anyway). A CDN DC has no login to end: it's just stopped.
  defp end_dc_sessions(sessions) do
    for {_dc_id, %{session: session, cdn?: cdn?}} <- sessions do
      true = Process.unlink(session)
      ending = if cdn?, do: &stop_there/1, else: &log_out_there/1
      {:ok, _task} = Task.start(fn -> ending.(session) end)
    end

    :ok
  end

  # Straight on the session (Telixir.Client.Requests depends on this module).
  defp log_out_there(session) do
    _answer = Session.invoke(session, %{_: :"auth.logOut"}, 5_000)
    stop_there(session)
  catch
    :exit, _gone -> :ok
  end

  defp stop_there(session) do
    :gen_statem.stop(session)
  catch
    :exit, _gone -> :ok
  end

  # Atoms and codes only: a decode error's term could hold bytes off the wire.
  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag({:socket, reason}) when is_atom(reason), do: {:socket, reason}
  defp reason_tag({:transport, code}) when is_integer(code), do: {:transport, code}
  defp reason_tag({:bad_msg, code}) when is_integer(code), do: {:bad_msg, code}
  defp reason_tag({:decode, reason}) when is_atom(reason), do: {:decode, reason}
  defp reason_tag({kind, _detail}) when is_atom(kind), do: kind
  defp reason_tag(_other), do: :other

  defp dc_id({:cdn, dc_id}), do: dc_id
  defp dc_id(dc_id), do: dc_id

  defp dc_of(state, session) do
    Enum.find_value(state.dc_sessions, fn
      {dc_id, %{session: ^session, cdn?: true}} -> {:cdn, dc_id}
      {dc_id, %{session: ^session}} -> dc_id
      _other -> nil
    end)
  end

  defp warn_unknown_key(state) do
    Logger.warning(
      "Telixir client #{inspect(state.config.name)}: the server says it doesn't know the " <>
        "account's auth key; keeping it. If this goes on, the login was ended elsewhere: " <>
        "log in again"
    )
  end

  defp deadline(:infinity), do: :infinity

  defp deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  defp notify(%{config: %{owner: nil}}, _event), do: :ok
  defp notify(%{config: config}, event), do: send(config.owner, {:tg, config.name, event})

  # The write runs outside this process, which relays every update (Telixir.Client.PeerSaver).
  defp save_peers_async(state, peers, from),
    do: %{state | peer_saver: PeerSaver.put(state.peer_saver, state.storage, peers, from)}
end
