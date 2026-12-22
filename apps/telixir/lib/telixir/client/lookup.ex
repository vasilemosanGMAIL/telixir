defmodule Telixir.Client.Lookup do
  @moduledoc """
  Finds clients in `Telixir.Client.Registry` and calls them.

  A client registers under its name; its registry value is its ready session entry (or `nil`
  while connecting), which callers read directly, without a process hop.
  """

  alias Telixir.Client.Peers
  alias Telixir.Client.Updates.Kind

  @registry Telixir.Client.Registry

  @typedoc "What `Telixir.invoke/3` needs, published in the registry."
  @type entry :: %{
          session: pid(),
          flood_sleep_threshold: non_neg_integer(),
          server_error_backoff: non_neg_integer(),
          name: term(),
          dc: pos_integer(),
          user_id: integer() | nil
        }

  @doc "The `GenServer` name of client `name`."
  @spec via(term()) :: GenServer.name()
  def via(name), do: {:via, Registry, {@registry, name, nil}}

  @doc "The `GenServer` name of client `name`'s updates engine (`Telixir.Client.Updates`)."
  @spec updates_via(term()) :: GenServer.name()
  def updates_via(name), do: {:via, Registry, {@registry, {:telixir_updates, name}, nil}}

  @doc "Sends client `name`'s updates engine `message`; dropped when it isn't running."
  @spec notify_updates(term(), term()) :: :ok
  def notify_updates(name, message) do
    engine = updates_via(name)
    GenServer.cast(engine, message)
  end

  @doc """
  Sends client `name`'s updates engine the `result` of `request`, with what Telegram's
  answer leaves out (`Telixir.Client.Updates.Kind.with_request/2`).
  """
  @spec notify_result(term(), map(), map()) :: :ok
  def notify_result(name, result, request) do
    object = Kind.with_request(result, request)
    notify_updates(name, {:result, object})
  end

  @doc """
  Publishes client `name`'s peer cache (`Telixir.Client.Peers`), called by its updates engine,
  which owns the table.
  """
  @spec publish_peers(term(), Peers.t()) :: :ok
  def publish_peers(name, table) do
    {_new, _old} =
      Registry.update_value(@registry, {:telixir_updates, name}, fn _old -> table end)

    :ok
  end

  @doc "Client `name`'s peer cache (`Telixir.Client.Peers`), readable from any process."
  @spec peers(term()) :: {:ok, Peers.t()} | {:error, Telixir.Error.t()}
  def peers(name) do
    case Registry.lookup(@registry, {:telixir_updates, name}) do
      [{_engine, table}] when table != nil -> {:ok, table}
      _not_running -> not_started(name)
    end
  end

  @doc "Empties client `name`'s peer cache now (on logout), if it has one."
  @spec clear_peers(term()) :: :ok
  def clear_peers(name) do
    case peers(name) do
      {:ok, table} -> Peers.clear(table)
      {:error, _not_started} -> :ok
    end
  end

  @doc """
  Registers the calling account supervisor (`Telixir.Client.Account`) of client `name`, so the pid
  that `Telixir.start_link/1` returns finds the client.
  """
  @spec register_account(term()) :: :ok
  def register_account(name) do
    # A second account with the same name fails a moment later, when its client can't
    # register: {:error, {:already_started, pid}} from Telixir.start_link/1.
    case Registry.register(@registry, {:telixir_account, name}, nil) do
      {:ok, _owner} -> :ok
      {:error, {:already_registered, _other}} -> :ok
    end
  end

  @doc "A client's pid and published entry, by name, client pid or account supervisor pid."
  @spec lookup(term()) :: {:ok, pid(), entry() | nil} | :error
  def lookup(pid) when is_pid(pid) do
    case own_keys(pid) do
      [{:telixir_account, name}] -> lookup(name)
      [name] -> lookup(name)
      [] -> :error
    end
  end

  def lookup(name) do
    case Registry.lookup(@registry, name) do
      [{pid, value}] -> {:ok, pid, value}
      [] -> :error
    end
  end

  @doc """
  Updates the account id in client `name`'s published entry (on login and logout), so
  `Telixir.Client.Client.user_id/1` reads it without a call; nothing while it isn't published.
  """
  @spec put_user_id(term(), integer() | nil) :: :ok
  def put_user_id(name, user_id) do
    {_new, _old} =
      Registry.update_value(@registry, name, fn
        %{} = entry -> %{entry | user_id: user_id}
        nil -> nil
      end)

    forget_me(name)
  end

  @doc """
  Keeps `user` as client `name`'s `Telixir.me/2`, if it's still the logged-in account; dropped by
  the next `put_user_id/2` or `publish/2`. Only the client's own process can call it.

  It's kept under its own key, `{:telixir_me, name}`, not in the entry: every request reads the
  entry, and a user with its raw TL map would make each of those reads copy about 2 KB.
  """
  @spec put_me(term(), Telixir.User.t()) :: :ok
  def put_me(name, %Telixir.User{id: id} = user) do
    case lookup(name) do
      {:ok, _pid, %{user_id: ^id}} -> keep_me(name, user)
      _other -> :ok
    end
  end

  defp keep_me(name, user) do
    case Registry.register(@registry, {:telixir_me, name}, user) do
      {:ok, _owner} ->
        :ok

      {:error, {:already_registered, _self}} ->
        {_new, _old} = Registry.update_value(@registry, {:telixir_me, name}, fn _old -> user end)
        :ok
    end
  end

  @doc """
  The user kept by `put_me/2` for client `client` (a name or pid), if it's still the
  logged-in account's; `:error` otherwise.
  """
  @spec me(term()) :: {:ok, Telixir.User.t()} | :error
  def me(client) do
    with {:ok, pid, %{user_id: id, name: name}} <- lookup(client),
         [{^pid, %Telixir.User{id: ^id} = me}] <- Registry.lookup(@registry, {:telixir_me, name}) do
      {:ok, me}
    else
      _none -> :error
    end
  end

  @doc "Publishes the ready entry of client `name` (called by the client itself)."
  @spec publish(term(), entry() | nil) :: :ok
  def publish(name, entry) do
    {_new, _old} = Registry.update_value(@registry, name, fn _old -> entry end)
    forget_me(name)
  end

  defp forget_me(name), do: Registry.unregister(@registry, {:telixir_me, name})

  # A client also holds its {:telixir_me, name} key (put_me/2): its name is the other one.
  defp own_keys(pid) do
    keys = Registry.keys(@registry, pid)
    for key <- keys, not match?({:telixir_me, _name}, key), do: key
  end

  @doc "Calls the client, turning a missing or stuck client into a `Telixir.Error`."
  @spec call(term(), term(), timeout()) :: term()
  def call(client, message, timeout) do
    case lookup(client) do
      {:ok, pid, _value} -> call_pid(pid, message, timeout)
      :error -> not_started(client)
    end
  end

  @doc "Calls a client pid, turning exits into a `Telixir.Error`."
  @spec call_pid(pid(), term(), timeout()) :: term()
  def call_pid(pid, message, timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _call} ->
      {:error, Telixir.Error.new(:timeout, "the client didn't answer in time")}

    :exit, _reason ->
      {:error, Telixir.Error.new(:not_started, "the client stopped")}
  end

  @doc "The error for a client that isn't running."
  @spec not_started(term()) :: {:error, Telixir.Error.t()}
  def not_started(client),
    do: {:error, Telixir.Error.new(:not_started, "no client named #{inspect(client)}")}
end
