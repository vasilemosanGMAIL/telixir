defmodule Telixir.Client.DcSession do
  @moduledoc """
  File requests: on the DC that stores a file (`Telixir.Client.Download`), and on the home DC's media
  session (uploads, and downloads of files the home DC stores). Runs in the caller's process,
  like `Telixir.Client.Requests`:

    1. gets the DC's session from `Telixir.Client.Client`, which starts it on first use, with the
       auth key saved for that DC
    2. imports the account's login there, once per key: `auth.exportAuthorization` on the
       home DC, then `auth.importAuthorization`, wrapped in `initConnection`, on the other
    3. sends the request, recovering like `Telixir.invoke/3`, at most twice:
       * `AUTH_KEY_UNREGISTERED` or `CONNECTION_NOT_INITED` - the login isn't imported on
         this session's key (a new key, say): imported again, then retried. It's never taken
         as a logout: a 401 here is about this DC's key, not the account's login
       * `FLOOD_WAIT` and `FLOOD_PREMIUM_WAIT` up to `:flood_sleep_threshold`, and server
         errors after `:server_error_backoff`, within the deadline

  Like the home DC's, each request is a `[:telixir, :request, ...]` span, with this DC as `:dc`,
  and each retry a `[:telixir, :request, :retry]` event (`Telixir.Telemetry`). Importing the login is a
  span of its own (`auth.importAuthorization`, or `initConnection` on the media session).

  **The home DC's media session.** A file part is up to 512 KiB: encrypting it takes about a
  millisecond, and sending it holds the session until the socket drains, seconds a part on a
  slow uplink. On the account's main session that held up every request, ack and update. So
  once logged in, file requests to the home DC go to a session of their own, with the home
  key (it's the same login) and its own session id. Instead of importing the login, its first
  request is `initConnection`, around `invokeWithoutUpdates`: Telegram sends that session no
  updates. Before login, the home DC's file requests go to the main session.

  **CDN DCs.** `open_cdn/3` finds the session of a CDN DC that a download was redirected to
  (`upload.fileCdnRedirect`). Starting one needs that DC's RSA keys: they're fetched with
  `help.getCdnConfig` on the home DC, once per session started. Nothing is imported there,
  and an `AUTH_KEY_UNREGISTERED` from one is just the error.

  **One lookup per transfer.** `open/3` finds the session (asking the client once) and
  `invoke_on/3` sends each part on it: the parts of a download or upload don't each wait on
  the client. Each part tells the client, without waiting, that the session is in use, so it
  isn't closed as idle in the middle of a transfer.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Config
  alias Telixir.Client.Connection
  alias Telixir.Client.Requests
  alias Telixir.Client.Telemetry
  alias Telixir.MTProto.Crypto.RSA

  @retries 2
  @reimport [:auth_key_unregistered, :connection_not_inited]
  @flood_waits [:flood_wait, :flood_premium_wait]

  @typedoc "A file session found by `open/3`, for `invoke_on/3`."
  @opaque handle :: %{
            client: term(),
            dc: pos_integer(),
            entry: map(),
            target: :home | Connection.dc_session()
          }

  @doc """
  Finds `client`'s file session for DC `dc_id` (`:home` for the home DC), starting it and
  carrying the login there (or initialising it) when needed, before `deadline`.
  """
  @spec open(term(), pos_integer() | :home, integer() | :infinity) ::
          {:ok, handle()} | {:error, Telixir.Error.t()}
  def open(client, dc_id, deadline) do
    # The home session first: until it's ready, other DCs' addresses aren't known.
    with {:ok, entry} <- Client.session(client, Requests.left(deadline)),
         dc = if(dc_id == :home, do: entry.dc, else: dc_id),
         {:ok, target} <- Client.dc_session(client, dc, Requests.left(deadline)) do
      ready(%{client: client, dc: dc, entry: entry, target: target}, deadline)
    end
  end

  @doc """
  Finds `client`'s session for CDN DC `dc_id`, starting it when needed (with the DC's keys
  from `help.getCdnConfig`), before `deadline`.
  """
  @spec open_cdn(term(), pos_integer(), integer() | :infinity) ::
          {:ok, handle()} | {:error, Telixir.Error.t()}
  def open_cdn(client, dc_id, deadline) do
    with {:ok, entry} <- Client.session(client, Requests.left(deadline)),
         {:ok, target} <- cdn_target(client, dc_id, deadline) do
      {:ok, %{client: client, dc: dc_id, entry: entry, target: target}}
    end
  end

  defp cdn_target(client, dc_id, deadline) do
    case Client.cdn_session(client, dc_id, nil, Requests.left(deadline)) do
      {:error, :needs_keys} ->
        with {:ok, keys} <- cdn_keys(client, dc_id, deadline),
             do: Client.cdn_session(client, dc_id, keys, Requests.left(deadline))

      found ->
        found
    end
  end

  # The keys the CDN DC's key exchange may use: only those help.getCdnConfig lists for it.
  defp cdn_keys(client, dc_id, deadline) do
    request = %{_: :"help.getCdnConfig"}

    with {:ok, %{public_keys: listed}} <-
           Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      keys =
        for %{dc_id: ^dc_id, public_key: pem} <- listed,
            {:ok, key} <- [RSA.from_pem(pem)],
            do: key

      case keys do
        [] ->
          {:error, Telixir.Error.new(:protocol, "help.getCdnConfig has no key for DC #{dc_id}")}

        keys ->
          {:ok, keys}
      end
    end
  end

  @doc "Sends `request` on a session from `open/3`, recovering as the module doc says."
  @spec invoke_on(handle(), Telixir.TL.Api.object(), integer() | :infinity) ::
          {:ok, term()} | {:error, Telixir.Error.t()}
  def invoke_on(%{target: :home} = handle, request, deadline),
    do: Requests.invoke(handle.client, request, timeout: Requests.left(deadline))

  def invoke_on(handle, request, deadline) do
    :ok = Client.dc_used(handle.client, handle.dc)
    job = job(handle, deadline)
    meta = %{client: job.entry.name, dc: job.dc, method: Telemetry.method(request)}
    Telemetry.span(meta, fn -> attempt(job, request, @retries) end)
  end

  @doc """
  Emits `[:telixir, :request, :retry]` for `request` on the session of `handle`, sent again
  elsewhere for `reason` (`Telixir.Telemetry`), without a wait.
  """
  @spec retried(handle(), Telixir.TL.Api.object(), atom(), Telixir.Error.t()) :: :ok
  def retried(handle, request, reason, error),
    do: Telemetry.retried({handle.entry.name, handle.dc}, request, reason, error, 0)

  defp job(%{target: target} = handle, deadline) do
    %{
      client: handle.client,
      dc: handle.dc,
      entry: handle.entry,
      session: target.session,
      home?: target.home?,
      cdn?: target.cdn?,
      deadline: deadline
    }
  end

  defp ready(%{target: :home} = handle, _deadline), do: {:ok, handle}
  defp ready(%{target: %{imported?: true}} = handle, _deadline), do: {:ok, handle}

  defp ready(handle, deadline) do
    job = job(handle, deadline)
    method = if job.home?, do: :initConnection, else: :"auth.importAuthorization"
    meta = %{client: job.entry.name, dc: job.dc, method: method}

    with {:ok, :ready} <- Telemetry.span(meta, fn -> ready_result(import_login(job)) end),
         do: {:ok, put_in(handle.target.imported?, true)}
  end

  defp ready_result(:ok), do: {:ok, :ready}
  defp ready_result({:error, error}), do: {:error, error}

  # The media session has the home key, so the login is already there: it needs only its
  # connection initialised, without subscribing it to updates.
  defp import_login(%{home?: true} = job) do
    quiet = %{_: :invokeWithoutUpdates, query: %{_: :"help.getNearestDc"}}

    with %Config{} = config <- Client.config(job.client),
         {:ok, _nearest} <-
           Requests.call(job.session, Config.wrap(config, quiet), Requests.left(job.deadline)) do
      Client.dc_imported(job.client, job.dc, job.session)
    end
  end

  defp import_login(job) do
    export = %{_: :"auth.exportAuthorization", dc_id: job.dc}

    with {:ok, %{id: id, bytes: bytes}} <-
           Requests.invoke(job.client, export, timeout: Requests.left(job.deadline)),
         %Config{} = config <- Client.config(job.client),
         login = %{_: :"auth.importAuthorization", id: id, bytes: bytes},
         {:ok, _authorization} <-
           Requests.call(job.session, Config.wrap(config, login), Requests.left(job.deadline)) do
      Client.dc_imported(job.client, job.dc, job.session)
    end
  rescue
    # The exported bytes act as the account on that DC: an exception here (none is expected)
    # must not carry them into the caller's crash report as a stack frame's arguments.
    error ->
      message = "importing the login on DC #{job.dc} failed (#{inspect(error.__struct__)})"
      {:error, Telixir.Error.new(:protocol, message)}
  end

  defp attempt(job, request, retries) do
    case Requests.call(job.session, request, Requests.left(job.deadline)) do
      {:ok, result} -> {:ok, result}
      {:error, error} -> recover(job, request, retries, error)
    end
  end

  defp recover(_job, _request, 0, error), do: {:error, error}

  defp recover(%{cdn?: true}, _request, _retries, %Telixir.Error{type: type} = error)
       when type in @reimport,
       do: {:error, error}

  defp recover(job, request, retries, %Telixir.Error{type: type} = error)
       when type in @reimport do
    :ok = Telemetry.retried({job.entry.name, job.dc}, request, :reimport, error, 0)
    with :ok <- import_login(job), do: attempt(job, request, retries - 1)
  end

  defp recover(job, request, retries, %Telixir.Error{type: type} = error)
       when type in @flood_waits do
    allowed? = error.value <= job.entry.flood_sleep_threshold
    pause(job, request, {retries, :flood_wait}, error, {allowed?, error.value * 1_000})
  end

  # The first retry waits the backoff, the second twice that (retries counts down from 2).
  defp recover(job, request, retries, error) do
    allowed? = Telixir.Error.server_error?(error)
    wait = job.entry.server_error_backoff * (@retries - retries + 1)
    pause(job, request, {retries, :server_error}, error, {allowed?, wait})
  end

  # An integer is always below :infinity in Erlang's term order.
  defp pause(job, request, {retries, reason}, error, {allowed?, wait}) do
    if allowed? and wait < Requests.left(job.deadline) do
      :ok = Telemetry.retried({job.entry.name, job.dc}, request, reason, error, wait)
      Process.sleep(wait)
      attempt(job, request, retries - 1)
    else
      {:error, error}
    end
  end
end
