defmodule Telixir.Client.Connection do
  @moduledoc """
  The session side of `Telixir.Client.Client`, as functions on its state: starting the
  `Telixir.MTProto.Session` for the home DC, sending `initConnection`, publishing the session when
  it's ready, moving to another DC, and saving to storage.
  """

  alias Telixir.Client.Config
  alias Telixir.Client.DC
  alias Telixir.Client.Lookup
  alias Telixir.Client.Waiting
  alias Telixir.MTProto.Session
  alias Telixir.Storage.Data

  @retry_init 1_000

  @typedoc "`Telixir.Client.Client` state."
  @type state :: %{
          # Peer saves running outside the client (`Telixir.Client.PeerSaver`).
          optional(:peer_saver) => map(),
          config: Config.t(),
          storage: {module(), term()},
          data: Data.t(),
          session: pid() | nil,
          waiting: %{reference() => Waiting.entry()},
          login_watchers: %{reference() => pid()},
          init: reference() | nil,
          tl_config: map() | nil,
          # When the config is asked for again (`Telixir.Client.ServerConfig`).
          refresh: struct(),
          dc_sessions: %{pos_integer() => dc_session()}
        }

  @typedoc """
  A session for files: on another DC, the home DC's media session (`home?`), or a CDN DC
  (`cdn?`). Whether the account's login is (taken to be) imported on it
  (`Telixir.Client.DcSession`), and when it was last asked for (monotonic ms), to close it once
  idle.
  """
  @type dc_session :: %{
          session: pid(),
          imported?: boolean(),
          home?: boolean(),
          cdn?: boolean(),
          used: integer()
        }

  @typedoc "Where the updates engine left off (`Telixir.Storage.Data` `updates`)."
  @type updates_state :: Data.updates_state()

  @doc """
  Saved data as the current `Telixir.Storage.Data`: data saved before a field existed lacks it, so
  the struct is rebuilt and the field gets its default.
  """
  @spec upgrade(Data.t() | nil) :: Data.t() | nil
  def upgrade(nil), do: nil
  def upgrade(%Data{} = data), do: struct(Data, Map.from_struct(data))

  @doc "Stored data for a client that has none yet: just the first DC to connect to."
  @spec new_data(Config.t()) :: Data.t()
  def new_data(config) do
    {dc_id, ip, port} = config.dc || DC.bootstrap(config.test)
    %Data{dc: dc_id, test: config.test, addresses: %{dc_id => {ip, port}}}
  end

  @doc "Starts the session for the home DC and sends `initConnection` on it."
  @spec connect(state()) :: state()
  def connect(state) do
    dc_id = state.data.dc
    {ip, port} = Map.fetch!(state.data.addresses, dc_id)
    # Telixir.Client.Client decides what a -404 does: see its :auth_key_unknown clause.
    opts = [unknown_key: :ask] ++ session_opts(state, {dc_id, ip, port})
    {:ok, session} = Session.start_link(opts)
    init_connection(%{state | session: session})
  end

  @doc """
  Starts a session on DC `address` for files there. On another DC, a key the server doesn't
  know is simply replaced (the default `unknown_key`): the account's login is imported again on
  the new key (`Telixir.Client.DcSession`), so no login hangs on it. That `-404` isn't authenticated,
  so a forged one makes at most one new key per 5 minutes per DC session (`Telixir.MTProto.Session`'s
  `:forget_interval`); between them it only costs a reconnect.

  The home DC's media session shares the logged-in home key, which only a login makes: like
  the main session, it keeps that key on a `-404` (`unknown_key: :ask`, and the client never
  answers a DC session's ask), so a forged one costs a reconnect, not every upload.

  A saved key for the DC was imported for this login (other DCs' keys are deleted at logout),
  so it's taken as imported: the first request finds out, and a 401 imports it again.
  """
  @spec start_dc_session(state(), DC.address(), integer()) :: {state(), dc_session()}
  def start_dc_session(state, {dc_id, _ip, _port} = address, now) do
    home? = dc_id == state.data.dc
    opts = keep_key(home?) ++ session_opts(state, address)
    {:ok, session} = Session.start_link(opts)
    # The home DC's media session has the login (the home key), but its connection needs
    # initConnection first (Telixir.Client.DcSession).
    saved? = Map.has_key?(state.data.auth_keys, dc_id)

    entry = %{
      session: session,
      imported?: saved? and not home?,
      home?: home?,
      cdn?: false,
      used: now
    }

    {put_in(state.dc_sessions[dc_id], entry), entry}
  end

  @doc """
  Starts a session on CDN DC `dc_id` (an address marked `cdn` in the last `help.getConfig`),
  whose auth key exchange accepts only `keys`, the DC's keys from `help.getCdnConfig`.

  A CDN DC knows no account: nothing is imported there, its key isn't saved (a new one after
  a restart costs a key exchange, and Telegram may drop it any time anyway), and its
  requests go without `initConnection`, which would tell it about the app.
  """
  # The keys are Telixir.MTProto.Crypto.RSA structs: naming the type would make this module's 11th
  # dependency, for a list it only passes on to the session.
  @spec start_cdn_session(state(), pos_integer(), [struct()], integer()) ::
          {:ok, state(), dc_session()} | :error
  def start_cdn_session(state, dc_id, keys, now) do
    case DC.cdn_addresses(state.tl_config, dc_id, state.config.obfuscated) do
      [{ip, port} | others] ->
        opts =
          [
            host: ip,
            port: port,
            dc: dc_id,
            test: state.config.test,
            owner: self(),
            max_pending: state.config.max_pending,
            keepalive: state.config.keepalive,
            obfuscated: state.config.obfuscated,
            fallbacks: others,
            rsa_keys: keys
          ] ++ optional(:proxy, state.config.proxy)

        {:ok, session} = Session.start_link(opts)
        entry = %{session: session, imported?: true, home?: false, cdn?: true, used: now}
        {:ok, put_in(state.dc_sessions[dc_id], entry), entry}

      [] ->
        :error
    end
  end

  @doc "Stops a DC session (idle, or after a logout or a move)."
  @spec stop_dc_session(pid()) :: :ok
  def stop_dc_session(session) do
    true = Process.unlink(session)
    :gen_statem.stop(session)
  end

  defp keep_key(true = _home?), do: [unknown_key: :ask]
  defp keep_key(false = _home?), do: []

  defp session_opts(state, {dc_id, ip, port}) do
    [
      host: ip,
      port: port,
      dc: dc_id,
      test: state.config.test,
      owner: self(),
      max_pending: state.config.max_pending,
      keepalive: state.config.keepalive,
      obfuscated: state.config.obfuscated,
      fallbacks: fallbacks(state, dc_id, {ip, port})
    ] ++
      optional(:proxy, state.config.proxy) ++
      optional(:auth_key, Map.get(state.data.auth_keys, dc_id)) ++
      optional(:rsa_keys, state.config.rsa_keys)
  end

  defp fallbacks(state, dc_id, address), do: addresses(state, dc_id) -- [address]

  @doc """
  Sends `invokeWithLayer(initConnection(help.getConfig))` from a task, unless one is already
  on its way; its result comes back to the client as a task reply.
  """
  @spec init_connection(state()) :: state()
  def init_connection(%{init: nil} = state) do
    request = Config.wrap(state.config, %{_: :"help.getConfig"})
    session = state.session
    task = Task.async(fn -> Session.invoke(session, request) end)
    %{state | init: task.ref}
  end

  def init_connection(state), do: state

  @doc "Handles the `initConnection` result: publish and wake waiting callers, or retry."
  @spec initialized(state(), {:ok, map()} | {:error, term()}) :: state()
  def initialized(state, {:ok, _tl_config}) do
    entry = %{
      session: state.session,
      flood_sleep_threshold: state.config.flood_sleep_threshold,
      server_error_backoff: state.config.server_error_backoff,
      name: state.config.name,
      dc: state.data.dc,
      user_id: state.data.user_id
    }

    :ok = Lookup.publish(state.config.name, entry)
    Waiting.ready(state, {:ok, entry})
  end

  def initialized(state, {:error, _error}) do
    Process.send_after(self(), :init, @retry_init)
    state
  end

  @doc "Replies now if the session is published, or queues the caller until it is."
  @spec wait(state(), GenServer.from(), integer() | :infinity) ::
          {:reply, Waiting.reply(), state()} | {:noreply, state()}
  def wait(state, from, deadline) do
    case Lookup.lookup(state.config.name) do
      {:ok, _pid, %{session: _session} = entry} -> {:reply, {:ok, entry}, state}
      _not_ready -> Waiting.add(state, from, deadline)
    end
  end

  @doc "Hides the session from callers until the next `initialized/2`."
  @spec unpublish(state()) :: state()
  def unpublish(state) do
    :ok = Lookup.publish(state.config.name, nil)
    state
  end

  @doc """
  Moves to another DC: stops the session, takes the new home DC into the state's data and
  connects there. The caller saves that data (`Telixir.Client.Saving`).
  """
  @spec move(state(), DC.address()) :: state()
  def move(state, {dc_id, ip, port}) do
    Process.unlink(state.session)
    :gen_statem.stop(state.session)
    # A DC session on the new home shares its key slot (auth_keys[dc_id]): a new key of its
    # own would replace the home's. It goes; the home session takes over.
    # The old home's media session goes too: it was initialised as the home's.
    {leaving, others} = Map.split(state.dc_sessions, [dc_id, state.data.dc])
    for {_dc, %{session: session}} <- leaving, do: stop_dc_session(session)
    addresses = Map.put(state.data.addresses, dc_id, {ip, port})
    moved = %{unpublish(state) | data: %{state.data | dc: dc_id, addresses: addresses}}
    connect(%{moved | session: nil, init: nil, dc_sessions: others})
  end

  @doc """
  Every address known for DC `dc_id`, in the order to try them: those of the last
  `help.getConfig`, then the saved one, which works even when the config doesn't list it.
  """
  @spec addresses(state(), pos_integer()) :: [{:inet.ip_address(), :inet.port_number()}]
  def addresses(state, dc_id) do
    listed = DC.addresses(state.tl_config, dc_id, state.config.obfuscated)
    saved = Map.get(state.data.addresses, dc_id)
    if saved in [nil | listed], do: listed, else: :lists.append(listed, [saved])
  end

  @doc """
  The address to start a session on DC `dc_id` with: the saved one, which worked before, unless
  the last `help.getConfig` asks for IPv6 (`force_try_ipv6`) or no longer lists it. The home
  DC's is kept in that last case: the account is connected through it.
  """
  @spec address(state(), pos_integer()) :: {:ok, DC.address()} | :error
  def address(state, dc_id) do
    saved = Map.get(state.data.addresses, dc_id)

    case {addresses(state, dc_id), keep_saved?(state, dc_id, saved)} do
      {[], _keep?} -> :error
      {_known, true} -> with_dc(saved, dc_id)
      {[first | _others], false} -> with_dc(first, dc_id)
    end
  end

  defp with_dc({ip, port}, dc_id), do: {:ok, {dc_id, ip, port}}

  defp keep_saved?(_state, _dc_id, nil), do: false

  defp keep_saved?(state, dc_id, saved) do
    not DC.ipv6_first?(state.tl_config) and
      (dc_id == state.data.dc or saved in DC.addresses(state.tl_config, dc_id, true))
  end

  defp optional(_key, nil), do: []
  defp optional(key, value), do: [{key, value}]
end
