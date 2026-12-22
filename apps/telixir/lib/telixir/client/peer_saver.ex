defmodule Telixir.Client.PeerSaver do
  @moduledoc """
  Writes the peer cache to storage outside the client process, one save at a time.

  The client relays every update from the session to the updates engine, so a save it ran
  itself delayed delivery by the save: 16 ms with 10k peers in a file storage, 71 ms with 50k
  (decrypt, merge, encrypt, write). Each save now runs in a process of its own, monitored by
  the client. A storage merges what it's given into what it has (read, merge, write), so two
  saves at once could lose rows: while one runs, the next ones wait here, in order, and go
  together when it ends.

  A crash in the save is logged with the exception's name only: the peers hold phone numbers.
  """

  alias Telixir.Client.PeerStore

  require Logger

  defstruct running: nil, running_waiters: [], pending: [], pending_waiters: []

  @typedoc "The save running (its monitor and pid), and what waits for it."
  @type t :: %__MODULE__{
          running: nil | {reference(), pid()},
          running_waiters: [GenServer.from()],
          pending: [PeerStore.peers()],
          pending_waiters: [GenServer.from()]
        }

  @doc "Nothing saving."
  @spec new() :: %__MODULE__{running: nil, running_waiters: [], pending: [], pending_waiters: []}
  def new, do: %__MODULE__{}

  @doc """
  Saves `peers`, now or after the save that is running. `from`, when given, gets `:ok` once
  they're written (`GenServer.reply/2`).
  """
  @spec put(t(), Telixir.Storage.storage(), PeerStore.peers(), GenServer.from() | nil) :: t()
  def put(saver, storage, peers, from) do
    waiters = if from, do: [from | saver.pending_waiters], else: saver.pending_waiters
    queued = %{saver | pending: [peers | saver.pending], pending_waiters: waiters}
    if queued.running, do: queued, else: start(queued, storage)
  end

  @doc """
  Handles a `:DOWN` for `ref`: when it's the running save, answers its waiters and starts what
  waited. `:error` for any other monitor.
  """
  @spec done(t(), Telixir.Storage.storage(), reference()) :: {:ok, t()} | :error
  def done(%{running: {ref, _pid}} = saver, storage, ref) do
    :ok = reply(saver.running_waiters)
    finished = %{saver | running: nil, running_waiters: []}
    {:ok, if(finished.pending == [], do: finished, else: start(finished, storage))}
  end

  def done(_saver, _storage, _ref), do: :error

  @doc """
  Waits for the running save, drops what's pending and answers every waiter (at logout: what
  wasn't written belongs to the account that left, and the cache is cleared next).
  """
  @spec drain(t()) :: t()
  def drain(%{running: nil} = saver), do: finish(saver)

  def drain(%{running: {ref, _pid}} = saver) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> finish(saver)
    end
  end

  defp finish(saver) do
    :ok = reply(saver.running_waiters ++ saver.pending_waiters)
    new()
  end

  defp start(saver, storage) do
    peers =
      saver.pending
      |> Enum.reverse()
      |> Enum.concat()

    {pid, ref} = spawn_monitor(fn -> save(storage, peers) end)

    %{
      saver
      | running: {ref, pid},
        running_waiters: saver.pending_waiters,
        pending: [],
        pending_waiters: []
    }
  end

  defp save(storage, peers) do
    PeerStore.put(storage, peers)
  catch
    kind, reason ->
      Logger.warning(
        "Telixir: saving the peer cache crashed (#{name(kind, reason, __STACKTRACE__)}); the " <>
          "client goes on, and the cache fills again from Telegram's answers"
      )
  end

  defp name(:error, reason, stack) do
    %{__struct__: module} = Exception.normalize(:error, reason, stack)
    inspect(module)
  end

  defp name(kind, _reason, _stack), do: "#{kind}"

  defp reply(waiters), do: Enum.each(waiters, &GenServer.reply(&1, :ok))
end
