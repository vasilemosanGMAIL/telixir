defmodule Telixir.Test.SessionLock do
  @moduledoc false

  # One run at a time per session file. Two runs on one account read each other's replies, and
  # two clients on one session write the same file.
  #
  # A run that has the lock listens on a loopback port and keeps an empty file next to the
  # session, `NAME.session.lock-HOST-PID-PORT-TOKEN`. Another run finds the file and asks the port for
  # the token: only a run that's still there can answer, so one that was killed leaves a file but
  # no lock. There's no NIF or program for a real file lock on every system. A file from another
  # host (a container that shares the folder, say) can't be checked, so it counts as a lock.
  #
  # Each run first puts its own file there, then looks for others, so of two that start together
  # at least one sees the other. Tokens are never used again, so a dead run's file can be
  # deleted without taking a live one's by mistake.

  use GenServer

  alias Telixir.Test.SessionLock.LockFile

  @type result :: {:ok, :acquired | :held} | {:error, String.t()}

  # Long enough for a busy machine; a port nobody listens on refuses at once (on Windows, after
  # about 2 s).
  @answer_timeout 5_000
  @question "telixir\r\n\r\n"

  # A connection these end has nobody of ours behind it.
  @dead [:econnrefused, :econnreset, :closed]

  @doc "Starts a run's locks: `:name`, and `:answer_timeout` (ms) to wait for another run's answer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {timeout, server_opts} = Keyword.pop(opts, :answer_timeout, @answer_timeout)
    GenServer.start_link(__MODULE__, timeout, server_opts)
  end

  @doc """
  Takes the lock of the session file at `path` for this run (the BEAM instance), until
  `release/2` or its end: `:held` if the run already had it. The error says who has it.
  """
  @spec acquire(Path.t(), GenServer.server()) :: result()
  def acquire(path, server \\ __MODULE__) do
    with {:error, _busy} <- GenServer.call(server, {:acquire, path}, :infinity) do
      # Two runs that started together may both have backed off: the wait is random, so one of
      # them gets it now.
      wait = :rand.uniform(400)
      Process.sleep(100 + wait)
      GenServer.call(server, {:acquire, path}, :infinity)
    end
  end

  @doc "Gives the lock of `path` back, if this run has it."
  @spec release(Path.t(), GenServer.server()) :: :ok
  def release(path, server \\ __MODULE__), do: GenServer.call(server, {:release, path}, :infinity)

  @impl GenServer
  def init(timeout) do
    # So terminate/2 deletes the files when the application stops.
    _previous = Process.flag(:trap_exit, true)
    {:ok, %{locks: %{}, timeout: timeout}}
  end

  @impl GenServer
  def handle_call({:acquire, path}, _from, %{locks: locks} = state) when is_map_key(locks, path),
    do: {:reply, {:ok, :held}, state}

  def handle_call({:acquire, path}, _from, state) do
    case lock(path, state.timeout) do
      {:ok, lock} -> {:reply, {:ok, :acquired}, put_in(state.locks[path], lock)}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:release, path}, _from, state) do
    {lock, rest} = Map.pop(state.locks, path)
    :ok = unlock(lock)
    {:reply, :ok, %{state | locks: rest}}
  end

  @impl GenServer
  def handle_info(_exit, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state),
    do: Enum.each(state.locks, fn {_path, lock} -> unlock(lock) end)

  defp lock(path, timeout) do
    options = [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}]
    random = :crypto.strong_rand_bytes(16)
    token = Base.encode16(random, case: :lower)

    with {:ok, listener} <- :gen_tcp.listen(0, options),
         {:ok, port} = :inet.port(listener),
         _pid = spawn_link(fn -> answer(listener, token) end),
         file = LockFile.name(path, port, token),
         lock = {listener, file},
         :ok <- create(lock),
         {:ok, others} <- others(path, lock) do
      alone(path, lock, others, timeout)
    else
      {:error, reason} ->
        {:error, "can't lock the session file #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp create({listener, file}) do
    with {:error, reason} <- LockFile.create(file) do
      :ok = :gen_tcp.close(listener)
      {:error, reason}
    end
  end

  defp others(path, {_listener, file} = lock) do
    with {:error, reason} <- LockFile.others(path, file) do
      :ok = unlock(lock)
      {:error, reason}
    end
  end

  defp alone(path, lock, others, timeout) do
    case Enum.find(others, &taken?(&1, timeout)) do
      nil ->
        {:ok, lock}

      other ->
        :ok = unlock(lock)
        {:error, busy(path, other)}
    end
  end

  defp busy(path, %{file: file} = other) do
    "another run is using the session #{path} (#{who(other)}). Two runs on one account read " <>
      "each other's replies, so this one stops: wait for the other to end, or use another " <>
      "account. If no other run is there, delete #{file}"
  end

  defp who(%{here?: true, pid: pid}), do: "process #{pid}"
  defp who(%{pid: pid}), do: "process #{pid} of another computer or container"

  defp unlock(nil), do: :ok

  defp unlock({listener, file}) do
    :ok = LockFile.delete(file)
    :gen_tcp.close(listener)
  end

  # Whether the run that made the file is there. If it can't be told, it is: a stopped or
  # overloaded one may not answer in time, and this one may be out of file descriptors. A dead
  # run's file is deleted.
  defp taken?(%{here?: false}, _timeout), do: true

  defp taken?(%{file: file, port: port, token: token}, timeout) do
    case ask(port, timeout) do
      {:ok, ^token} ->
        true

      {:error, reason} when reason not in @dead ->
        true

      _nobody_or_another_program ->
        :ok = LockFile.delete(file)
        false
    end
  end

  defp ask(port, timeout) do
    options = [:binary, packet: :raw, active: false]

    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, options, timeout) do
      _sent = :gen_tcp.send(socket, @question)
      answer = :gen_tcp.recv(socket, 32, timeout)
      :ok = :gen_tcp.close(socket)
      answer
    end
  end

  # Tells whoever connects the token, until the listener closes.
  defp answer(listener, token) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        _sent = :gen_tcp.send(socket, token)
        # Closed only after the other side read it: closing with its question unread would reset
        # the connection, and could lose the answer.
        _question = :gen_tcp.recv(socket, 0, @answer_timeout)
        :ok = :gen_tcp.close(socket)
        answer(listener, token)

      {:error, :closed} ->
        :ok

      # Out of file descriptors, say: the lock is still held, so it goes on answering.
      {:error, _temporary} ->
        Process.sleep(100)
        answer(listener, token)
    end
  end
end
