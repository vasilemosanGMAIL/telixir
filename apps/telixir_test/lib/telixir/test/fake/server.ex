defmodule Telixir.Test.Fake.Server do
  # The fake's one process: connections, the wire format, the fake Telegram, watchers
  # and logging meet here so answers and pushes keep their order.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The process behind a `Telixir.Test.Fake`: a local MTProto server on `127.0.0.1` that the client
  reaches over TCP, with the auth key it was given in its storage. So there's no key
  exchange and no login: the client starts logged in.

  Each connection has a reader (`Telixir.Test.Fake.Connection`) that hands this process every
  packet. Here it's decrypted, answered by `Telixir.Test.Fake.Telegram` and the answer sent back
  (`Telixir.Test.Fake.Wire`). Pushed updates go out on the connection that last asked for them, as
  Telegram does: the last one to send an API request, except a file request (`upload.*`) or
  one inside `invokeWithoutUpdates`, which is how a client's media session opens. So a file
  part sent after a message doesn't take its replies. One process holds it all, so answers
  and pushes keep their order.

  A test process waiting on an assertion registers with `watch/1`: after each change (a
  request answered, an update pushed, a handler crash), every watcher gets `:telixir_fake_changed`,
  so assertions wake when there's something new instead of polling.
  """

  use GenServer

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Redact
  alias Telixir.Test.Fake.Connection
  alias Telixir.Test.Fake.Telegram
  alias Telixir.Test.Fake.Watchers
  alias Telixir.Test.Fake.Wire
  alias Telixir.TL.Api

  require Logger

  @doc "Starts a server for account `me` (see `Telixir.Test.Fake.start/1`)."
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(me), do: GenServer.start_link(__MODULE__, me)

  @doc "What the client's storage needs: the server's port and its auth key."
  @spec setup(pid()) :: %{port: :inet.port_number(), auth_key: AuthKey.t()}
  def setup(server), do: GenServer.call(server, :setup)

  @doc """
  Runs `fun` on the fake's state and pushes the updates it returns, in order. An
  `ArgumentError` it raises (an unknown user id, say) is raised again in the caller.
  """
  @spec update(pid(), (Telegram.t() -> {result, [map()], Telegram.t()})) :: result
        when result: term()
  def update(server, fun) do
    case GenServer.call(server, {:update, fun}) do
      {:ok, result} -> result
      {:raise, exception} -> raise exception
    end
  end

  @doc "The fake's state."
  @spec state(pid()) :: Telegram.t()
  def state(server), do: GenServer.call(server, :state)

  @doc "Sends the caller `:telixir_fake_changed` after each change, until it exits."
  @spec watch(pid()) :: :ok
  def watch(server), do: GenServer.call(server, {:watch, self()})

  @doc "Stops `watch/1` for the caller (`:telixir_fake_changed` already sent may still arrive)."
  @spec unwatch(pid()) :: :ok
  def unwatch(server), do: GenServer.call(server, {:unwatch, self()})

  @doc """
  Records a handler crash (from the `[:telixir, :handler, :exception]` event of the fake's client),
  for the next assertion to report.
  """
  @spec crashed(pid(), map()) :: :ok
  def crashed(server, crash), do: GenServer.cast(server, {:crashed, crash})

  # Neither the auth key nor the chats show in crash reports.
  @impl GenServer
  def format_status(status), do: Redact.format_status(status)

  @impl GenServer
  def init(me) do
    options = [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    {:ok, port} = :inet.port(listener)
    :ok = Connection.accept_all(listener, self())
    secret = :crypto.strong_rand_bytes(256)
    key = AuthKey.new(secret)
    telegram = Telegram.new(me, port)

    {:ok,
     %{
       telegram: telegram,
       key: key,
       port: port,
       last_id: 0,
       last: nil,
       updates_to: nil,
       watchers: Watchers.new()
     }}
  end

  @impl GenServer
  def handle_call(:setup, _from, state),
    do: {:reply, %{port: state.port, auth_key: state.key}, state}

  def handle_call(:state, _from, state), do: {:reply, state.telegram, state}

  def handle_call({:unwatch, pid}, _from, state),
    do: {:reply, :ok, %{state | watchers: Watchers.unwatch(state.watchers, pid)}}

  def handle_call({:watch, pid}, _from, state),
    do: {:reply, :ok, %{state | watchers: Watchers.watch(state.watchers, pid)}}

  def handle_call({:update, fun}, _from, state) do
    {result, updates, telegram} = fun.(state.telegram)
    pushed = Enum.reduce(updates, %{state | telegram: telegram}, &push/2)
    {:reply, {:ok, result}, notify(pushed)}
  rescue
    exception in ArgumentError -> {:reply, {:raise, exception}, state}
  end

  # A packet from a connection (`Telixir.Test.Fake.Connection`).
  def handle_call({:packet, socket, packet}, _from, state) do
    case Wire.decrypt(state.key, packet) do
      {:ok, message} ->
        answered =
          message
          |> Wire.messages()
          |> Enum.reduce(state, &request(%{&2 | last: {socket, &1}}, &1))

        {:reply, :ok, notify(answered)}

      {:error, _reason} ->
        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_cast({:crashed, crash}, state) do
    crashes = [crash | state.telegram.crashes]
    {:noreply, notify(%{state | telegram: %{state.telegram | crashes: crashes}})}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state),
    do: {:noreply, %{state | watchers: Watchers.down(state.watchers, pid)}}

  def handle_info(_other, state), do: {:noreply, state}

  defp notify(state) do
    :ok = Watchers.notify(state.watchers)
    state
  end

  # Acks, pings and other service messages aren't API requests: they need no answer.
  defp request(state, message) do
    case Api.decode(message.body) do
      {:ok, request} -> answer(subscribe(state, request), message, unwrap(request))
      {:error, _not_api} -> state
    end
  end

  # The connection of this request gets the updates from now on, if the request asks for them.
  defp subscribe(state, request) do
    if subscribing?(request), do: %{state | updates_to: state.last}, else: state
  end

  defp subscribing?(%{_: :invokeWithoutUpdates}), do: false

  defp subscribing?(%{_: wrapper, query: query})
       when wrapper in [:invokeWithLayer, :initConnection],
       do: subscribing?(query)

  defp subscribing?(%{_: name}) do
    method = Atom.to_string(name)
    not String.starts_with?(method, "upload.")
  end

  defp unwrap(%{_: :invokeWithLayer, query: query}), do: unwrap(query)
  defp unwrap(%{_: :initConnection, query: query}), do: unwrap(query)
  defp unwrap(%{_: :invokeWithoutUpdates, query: query}), do: unwrap(query)
  defp unwrap(request), do: request

  defp answer(state, message, request) do
    case Telegram.handle(request, state.telegram) do
      {:no_answer, telegram} ->
        %{state | telegram: telegram}

      {answer, telegram} ->
        :ok = warn_not_faked(answer, request)
        {pushes, cleared} = Telegram.take_push(telegram)
        answered = send_body(%{state | telegram: cleared}, Wire.result(message.msg_id, answer))
        # Telegram sends a request's member updates apart, after its answer.
        Enum.reduce(pushes, answered, &push/2)
    end
  end

  # The client gets an RPC error, which a handler may swallow: the log says what's missing.
  defp warn_not_faked({:error, 400, "METHOD_NOT_FAKED"}, %{_: method}) do
    Logger.warning(
      "Telixir.Test.Fake doesn't fake #{method} yet: the client got " <>
        "{:error, %Telixir.Error{message: \"METHOD_NOT_FAKED\"}}"
    )
  end

  defp warn_not_faked(_answer, _request), do: :ok

  defp push(updates, state) do
    body = Api.encode(updates)
    send_to(state, state.updates_to, body)
  end

  # An answer goes on the connection of its request.
  defp send_body(state, body), do: send_to(state, state.last, body)

  defp send_to(state, nil, _body), do: state

  defp send_to(state, {socket, message}, body) do
    {frame, last_id} = Wire.frame(state.key, message, body, state.last_id)
    # A closed connection: the client reconnects, and catches up by itself.
    _sent = :gen_tcp.send(socket, frame)
    %{state | last_id: last_id}
  end
end
