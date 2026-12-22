defmodule Telixir.Client.Requests do
  # Telixir.Client.Telemetry (the request span and retry events, shared with
  # Telixir.Client.DcSession)
  # makes the 11th: the events belong on the request path, and splitting the retries out to
  # stay under 10 would only hide it.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The request path behind `Telixir.invoke/3`, `Telixir.me/2`, `Telixir.authorized?/1` and `Telixir.log_out/2`
  (used by `Telixir.Auth` too): it runs in the caller's process and talks to the session directly.

  Recovers, then retries, at most twice in all:

    * `FLOOD_WAIT_X` and `FLOOD_PREMIUM_WAIT_X` - sleeps X seconds, up to the client's
      `:flood_sleep_threshold`
    * Telegram's transient server errors (`Telixir.Error.server_error?/1`: 500, `-500`, `-503`) -
      waits the client's `:server_error_backoff` (1 s), doubled on the second retry. Sending
      again is safe: a message keeps its `random_id`, and Telegram drops a duplicate by it
    * `PHONE_`, `USER_` and `NETWORK_MIGRATE_X` - moves the client to DC X
    * `CONNECTION_NOT_INITED` - sends `initConnection` again

  The whole call, retries and waits included, keeps to its `:timeout`: a wait longer than the
  time left returns the error at once. Other errors (a bad request, a missing right) come back
  as they are: sending them again would fail the same way. Errors that mean the account was
  logged out are reported to the client.

  Each call is a `[:telixir, :request, ...]` span, and each retry a `[:telixir, :request, :retry]` event
  (`Telixir.Telemetry`). The span starts once the session is ready, so time spent waiting for a
  connection isn't in it.

  Results that are `Updates` objects (from sending a message, say) also go to the account's
  updates engine, since they move its sequences, and it stores their users and chats in the
  peer cache. Any other result that lists `users` and `chats` is stored there by the caller
  (`Telixir.Client.Peers`), so a peer seen in any answer can be named by id or username later.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Lookup
  alias Telixir.Client.Peers
  alias Telixir.Client.Telemetry
  alias Telixir.MTProto.Session

  @default_timeout 30_000
  @retries 2
  @home_moves [:phone_migrate, :user_migrate, :network_migrate]
  # FLOOD_PREMIUM_WAIT_X is the same 420 wait (uploads on accounts without Premium).
  @flood_waits [:flood_wait, :flood_premium_wait]

  @updates [
    :updates,
    :updatesCombined,
    :updateShort,
    :updateShortMessage,
    :updateShortChatMessage,
    :updateShortSentMessage,
    :updatesTooLong
  ]

  # Their answer (messages.affectedMessages) moves the engine's pts: it gets the request too,
  # to rebuild the deletion or the reading (Telixir.Client.Updates.Kind.with_request/2).
  defguardp affects_pts?(request)
            when is_map_key(request, :_) and
                   :erlang.map_get(:_, request) in [
                     :"messages.deleteMessages",
                     :"channels.deleteMessages",
                     :"messages.readHistory"
                   ]

  @doc "See `Telixir.invoke/3`."
  @spec invoke(term(), Telixir.TL.Api.object(), keyword()) ::
          {:ok, term()} | {:error, Telixir.Error.t()}
  def invoke(client, request, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    deadline = deadline(timeout)

    with {:ok, entry} <- Client.session(client, timeout) do
      meta = %{client: entry.name, dc: entry.dc, method: Telemetry.method(request)}

      Telemetry.span(meta, fn ->
        attempt(client, entry, request, deadline, @retries)
      end)
    end
  end

  @doc "See `Telixir.me/2`."
  @spec me(term(), keyword()) :: {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def me(client, opts \\ []) do
    opts = Keyword.validate!(opts, refresh: false)
    cached = if opts[:refresh], do: :error, else: Lookup.me(client)

    case cached do
      {:ok, me} -> {:ok, me}
      :error -> fetch_me(client)
    end
  end

  defp fetch_me(client) do
    case invoke(client, %{_: :"users.getUsers", id: [%{_: :inputUserSelf}]}) do
      {:ok, [%{_: :user} = raw]} -> {:ok, keep_me(client, Telixir.User.from_tl(raw))}
      {:ok, _other} -> {:error, Telixir.Error.new(:protocol, "users.getUsers returned no user")}
      {:error, error} -> {:error, error}
    end
  end

  defp keep_me(client, user) do
    # Best effort: a client that stopped meanwhile just keeps nothing.
    _kept = Client.keep_me(client, user)
    user
  end

  @doc "See `Telixir.authorized?/1`."
  @spec authorized?(term()) :: boolean()
  def authorized?(client), do: is_integer(Client.user_id(client))

  @doc "See `Telixir.log_out/2`."
  @spec log_out(term(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def log_out(client, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)

    with {:ok, _result} <- invoke(client, %{_: :"auth.logOut"}, opts) do
      Client.logged_out(client, :log_out)
    end
  end

  defp attempt(client, entry, request, deadline, retries) do
    case call(entry.session, request, left(deadline)) do
      {:ok, %{_: name} = result} when name in @updates ->
        forward(entry, result, request)

      {:ok, %{_: :"messages.affectedMessages"} = result} when affects_pts?(request) ->
        forward(entry, result, request)

      {:ok, result} ->
        {:ok, remember(entry.name, result)}

      {:error, error} ->
        recover(client, entry, request, {deadline, retries}, error)
    end
  end

  defp recover(_client, _entry, _request, {_deadline, 0}, error), do: {:error, error}

  defp recover(client, entry, request, {deadline, retries}, %Telixir.Error{type: type} = error)
       when type in @flood_waits do
    wait = error.value * 1_000

    # An integer is always below :infinity in Erlang's term order.
    if error.value <= entry.flood_sleep_threshold and wait < left(deadline) do
      :ok = Telemetry.retried({entry.name, entry.dc}, request, :flood_wait, error, wait)
      Process.sleep(wait)
      attempt(client, entry, request, deadline, retries - 1)
    else
      {:error, error}
    end
  end

  # Only these move the account. FILE_MIGRATE and STATS_MIGRATE name the DC of one file or one
  # statistics request, where the account has no auth key: following them would move the
  # logged-in account there. They go back to the caller.
  defp recover(client, entry, request, {deadline, retries}, %Telixir.Error{type: type} = error)
       when type in @home_moves do
    :ok = Telemetry.retried({entry.name, entry.dc}, request, :migrate, error, 0)

    with {:ok, entry} <- Client.migrate(client, error.value, left(deadline)) do
      attempt(client, entry, request, deadline, retries - 1)
    end
  end

  defp recover(
         client,
         entry,
         request,
         {deadline, retries},
         %Telixir.Error{type: :connection_not_inited} = error
       ) do
    :ok = Telemetry.retried({entry.name, entry.dc}, request, :reinit, error, 0)

    with {:ok, entry} <- Client.reinit(client, left(deadline)) do
      attempt(client, entry, request, deadline, retries - 1)
    end
  end

  defp recover(client, entry, request, budget, error) do
    if Telixir.Error.server_error?(error),
      do: retry_later(client, entry, request, budget, error),
      else: give_up(client, error)
  end

  # The first retry waits the backoff, the second twice that (retries counts down from 2),
  # within the call's deadline.
  defp retry_later(client, entry, request, {deadline, retries}, error) do
    pause = entry.server_error_backoff * (@retries - retries + 1)

    if pause < left(deadline) do
      :ok = Telemetry.retried({entry.name, entry.dc}, request, :server_error, error, pause)
      Process.sleep(pause)
      attempt(client, entry, request, deadline, retries - 1)
    else
      {:error, error}
    end
  end

  defp give_up(client, error) do
    # Best effort: the caller gets the error even if the client can't record it.
    _recorded = if Telixir.Error.logged_out?(error), do: Client.logged_out(client, error.type)
    {:error, error}
  end

  @doc """
  Stores the users and chats of `result` in client `name`'s peer cache, when it lists them
  and the cache is running. Returns `result`.
  """
  @spec remember(term(), term()) :: term()
  def remember(name, %{users: users, chats: chats} = result)
      when is_list(users) and is_list(chats) do
    _stored = with {:ok, peers} <- Lookup.peers(name), do: Peers.store(peers, result)
    result
  end

  def remember(_name, result), do: result

  @doc "The deadline of a call with `timeout` ms (monotonic ms), for `left/1`."
  @spec deadline(timeout()) :: integer() | :infinity
  def deadline(:infinity), do: :infinity

  def deadline(timeout) when is_integer(timeout),
    do: System.monotonic_time(:millisecond) + timeout

  @doc "What's left of a call's time; at least 1 ms, so a late step fails as a timeout."
  @spec left(integer() | :infinity) :: timeout()
  def left(:infinity), do: :infinity

  def left(deadline) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 1)

  # The engine gets the request too where Telegram's answer leaves the message out.
  defp forward(entry, result, request) do
    :ok = Lookup.notify_result(entry.name, result, request)
    {:ok, result}
  end

  @doc """
  Sends `request` on `session` once, with no recovery, and returns MTProto errors as
  `Telixir.Error`s (for sessions other than the home one: `Telixir.Client.DcSession`).
  """
  @spec call(pid(), Telixir.TL.Api.object(), timeout()) ::
          {:ok, term()} | {:error, Telixir.Error.t()}
  def call(session, request, timeout) do
    case Session.invoke(session, request, timeout) do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Telixir.Error.from_mtproto(error)}
    end
  catch
    :exit, {:timeout, _call} ->
      {:error, Telixir.Error.new(:timeout, "no answer in #{timeout} ms")}

    :exit, _reason ->
      {:error, Telixir.Error.new(:network, "the session stopped")}
  end
end
