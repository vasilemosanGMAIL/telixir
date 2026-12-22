defmodule Telixir.Test.Fake.Setup do
  @moduledoc """
  Starts what `Telixir.Test.Fake.start/1` returns, under the test's supervisor: the server, a
  `Telixir.Storage.Memory` that already holds the server's auth key and the account (so the
  client starts logged in), the client, and the handlers. It returns once the client's
  updates engine has synced: updates pushed before that would be dropped.

  Handlers start with `crash_details: true` (the fake's data is made up), and the client's
  `[:telixir, :handler, :exception]` events go to the server, so the next assertion fails with
  the crash instead of "got nothing".
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2, on_exit: 1]

  alias Telixir.Client.Updates
  alias Telixir.Test.Fake.Server

  @doc """
  Starts a server for `me` and a client named `name` on it, with more `client` options.
  Returns `%{client: name, server: pid}`.
  """
  @spec start(map(), term(), keyword()) :: %{client: term(), server: pid()}
  def start(me, name, client) do
    server = start_supervised!({Server, me}, id: {Server, name})
    opts = client_opts(name, server, me, client)
    _client = start_supervised!({Telixir, opts}, id: name)
    :ok = watch_crashes(name, server)
    :ok = await_sync(name, 100)
    %{client: name, server: server}
  end

  @doc "A `:telemetry` handler: sends a crash of client `name`'s handlers to the server."
  @spec crash_event([atom()], map(), map(), %{client: term(), server: pid()}) :: :ok
  def crash_event(_event, _measurements, %{client: name} = metadata, %{client: name} = config),
    do: Server.crashed(config.server, metadata)

  def crash_event(_event, _measurements, _metadata, _config), do: :ok

  defp watch_crashes(name, server) do
    id = {__MODULE__, name}
    config = %{client: name, server: server}

    :ok =
      :telemetry.attach(id, [:telixir, :handler, :exception], &__MODULE__.crash_event/4, config)

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc "Starts `Telixir.Handler` `module`, or `{module, options}`, for client `name`."
  @spec handler(module() | {module(), keyword()}, term()) :: pid()
  def handler({module, opts}, name) do
    with_client =
      opts
      |> Keyword.put(:client, name)
      |> Keyword.put_new(:crash_details, true)

    start_supervised!({module, with_client}, id: {module, name})
  end

  def handler(module, name), do: handler({module, []}, name)

  defp client_opts(name, server, me, extra) do
    %{port: port} = setup = Server.setup(server)
    storage = start_supervised!({Agent, fn -> stored(setup, me) end}, id: {:storage, name})

    base = [
      name: name,
      api_id: 1,
      api_hash: "tg-test-fake",
      test: true,
      dc: {2, {127, 0, 0, 1}, port},
      storage: {Telixir.Storage.Memory, agent: storage}
    ]

    Keyword.merge(base, extra)
  end

  # Logged in, with no updates state yet: the engine asks updates.getState, and has synced
  # once it has the answer.
  defp stored(%{port: port, auth_key: key}, me) do
    data = %Telixir.Storage.Data{
      dc: 2,
      test: true,
      addresses: %{2 => {{127, 0, 0, 1}, port}},
      auth_keys: %{2 => %{auth_key: key, server_salt: <<1::64>>, time_offset: 0}},
      user_id: me.id,
      updates: nil
    }

    %{data: data, peers: %{}}
  end

  # The engine answers once synced; it may not be registered yet right after the start.
  defp await_sync(name, attempts) do
    case Updates.await_synced(name) do
      :ok -> :ok
      :not_running when attempts > 0 -> await_sync_later(name, attempts - 1)
      _never -> raise "Telixir.Test.Fake: the client never synced its updates"
    end
  end

  defp await_sync_later(name, attempts) do
    Process.sleep(10)
    await_sync(name, attempts)
  end
end
