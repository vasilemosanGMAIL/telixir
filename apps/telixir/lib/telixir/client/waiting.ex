defmodule Telixir.Client.Waiting do
  @moduledoc """
  Bounded callers waiting for a ready client. Each entry has a deadline timer and a caller
  monitor, indexed by monitor reference for constant-time removal without retaining dead calls.

  Also the processes waiting for a QR login scan (`watch_login_token/2`).
  """

  alias Telixir.Client.LoginToken

  @type reply :: {:ok, Telixir.Client.Lookup.entry()} | {:error, Telixir.Error.t()}

  @type entry :: %{
          from: GenServer.from(),
          timer: reference() | nil,
          deadline: integer() | :infinity
        }

  @type state :: %{required(:waiting) => %{reference() => entry()}, optional(atom()) => term()}

  @typedoc "A client state that tracks login-token watchers."
  @type watching :: %{
          required(:login_watchers) => %{reference() => pid()},
          optional(atom()) => term()
        }

  @doc "Queues a caller until the connection is ready or its deadline expires."
  @spec add(map(), GenServer.from(), integer() | :infinity) ::
          {:reply, term(), map()} | {:noreply, map()}
  def add(state, from, deadline) do
    cond do
      expired?(deadline) ->
        {:reply, timeout_error(), state}

      map_size(state.waiting) >= state.config.max_pending ->
        {:reply, {:error, Telixir.Error.new(:overloaded, "the client waiting limit was reached")},
         state}

      true ->
        monitor(state, from, deadline)
    end
  end

  @doc """
  Removes an expired or dead caller and releases its timer and monitor (or forgets a
  login-token watcher that exited).
  """
  @spec remove(map(), reference()) :: map()
  def remove(state, ref) do
    state = forget_watcher(state, ref)

    case Map.pop(state.waiting, ref) do
      {nil, _waiting} ->
        state

      {entry, waiting} ->
        release(ref, entry)
        GenServer.reply(entry.from, timeout_error())
        %{state | waiting: waiting}
    end
  end

  @doc "Replies to all waiting callers and releases their tracking resources."
  @spec ready(state(), term()) :: state()
  def ready(state, reply) do
    Enum.each(state.waiting, fn {ref, entry} ->
      release(ref, entry)
      GenServer.reply(entry.from, if(expired?(entry.deadline), do: timeout_error(), else: reply))
    end)

    %{state | waiting: %{}}
  end

  @doc """
  Registers `pid` for `{:telixir_login_token, ref}` notices when a QR login code is scanned (see
  `Telixir.Client.Client.watch_login_token/1`). The watcher is monitored, so `remove/2` on its
  `:DOWN` forgets it.
  """
  @spec watch_login_token(watching(), pid()) :: {reference(), watching()}
  def watch_login_token(state, pid) do
    ref = Process.monitor(pid)
    {ref, put_in(state.login_watchers[ref], pid)}
  end

  @doc "Stops a login-token watch."
  @spec unwatch_login_token(watching(), reference()) :: watching()
  def unwatch_login_token(state, ref) do
    Process.demonitor(ref, [:flush])
    %{state | login_watchers: Map.delete(state.login_watchers, ref)}
  end

  @doc "Tells the login-token watchers when an update `body` is `updateLoginToken`."
  @spec login_token_update(watching(), binary()) :: :ok
  def login_token_update(%{login_watchers: watchers}, body) do
    if map_size(watchers) > 0 and LoginToken.update?(body) do
      Enum.each(watchers, fn {ref, pid} -> send(pid, {:telixir_login_token, ref}) end)
    end

    :ok
  end

  defp forget_watcher(%{login_watchers: watchers} = state, ref),
    do: %{state | login_watchers: Map.delete(watchers, ref)}

  defp forget_watcher(state, _ref), do: state

  defp monitor(state, {pid, _tag} = from, deadline) do
    ref = Process.monitor(pid)
    timer = timer(deadline, ref)
    entry = %{from: from, timer: timer, deadline: deadline}
    {:noreply, %{state | waiting: Map.put(state.waiting, ref, entry)}}
  end

  defp timer(:infinity, _ref), do: nil

  defp timer(deadline, ref),
    do: Process.send_after(self(), {:wait_expired, ref}, max(0, deadline - now()))

  defp release(ref, entry) do
    _remaining = if entry.timer, do: Process.cancel_timer(entry.timer)
    Process.demonitor(ref, [:flush])
  end

  defp expired?(:infinity), do: false
  defp expired?(deadline), do: deadline <= now()
  defp now, do: System.monotonic_time(:millisecond)

  defp timeout_error,
    do: {:error, Telixir.Error.new(:timeout, "the client didn't answer in time")}
end
