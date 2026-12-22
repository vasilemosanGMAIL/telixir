defmodule Telixir.Client.Updates.Fetcher do
  @moduledoc """
  The requests the updates engine (`Telixir.Client.Updates`) is waiting for: `updates.getState`,
  `updates.getDifference` and `updates.getChannelDifference`, each run in a `Task` so the
  engine never blocks on the network or on a flood wait.

  Each request has a key: `:state`, `:common`, or `{:channel, id}`. A key runs at most once at
  a time. At most four channel differences run together (mtcute fetches several too); more
  wait in order. A failed key is retried by one timer for all of them, after the server's
  `FLOOD_WAIT` or a backoff that doubles from 5 s up to 5 minutes.

  The task's result reaches the engine as `{ref, result}` (or `{:DOWN, ref, ...}` when it
  crashes), which it hands to `finished/2`. The result is decoded in the task and copied to
  the engine once; differences are rare enough for that.
  """

  @parallel_channels 4
  @base_retry 5_000
  @max_retry 5 * 60_000

  defstruct running: %{}, queued: [], retrying: %{}, retry_timer: nil, failures: 0

  @typedoc "What a request is for."
  @type key :: :state | :common | {:channel, integer()}

  @typedoc "The engine's running and waiting requests."
  @type t :: %__MODULE__{
          running: %{reference() => {key(), pid()}},
          # Newest first.
          queued: [key()],
          retrying: %{key() => true},
          retry_timer: reference() | nil,
          failures: non_neg_integer()
        }

  @doc "No requests yet."
  @spec new() :: %__MODULE__{
          running: %{},
          queued: [],
          retrying: %{},
          retry_timer: nil,
          failures: 0
        }
  def new, do: %__MODULE__{}

  @doc "Whether a request is running (the engine holds incoming updates until none is)."
  @spec busy?(t()) :: boolean()
  def busy?(%__MODULE__{running: running}), do: map_size(running) > 0

  @doc """
  Runs `request` (a zero-arity function returning `{:ok, result} | {:error, error}`) for
  `key`, unless that key is already running or waiting; a channel waits when
  #{@parallel_channels} are running.
  """
  @spec run(t(), key(), (-> term())) :: t()
  def run(%__MODULE__{} = fetcher, key, request) do
    cond do
      running?(fetcher, key) or key in fetcher.queued -> fetcher
      channel?(key) and channels_running(fetcher) >= @parallel_channels -> queue(fetcher, key)
      true -> start(fetcher, key, request)
    end
  end

  @doc """
  Takes the request whose task answered (`ref`): `{:ok, key, fetcher}`, or `:error` for a
  reference it doesn't know (a request cancelled by `cancel/1`).
  """
  @spec finished(t(), reference()) :: {:ok, key(), t()} | :error
  def finished(%__MODULE__{running: running} = fetcher, ref) do
    case Map.pop(running, ref) do
      {{key, _pid}, rest} -> {:ok, key, %{fetcher | running: rest}}
      {nil, _running} -> :error
    end
  end

  @doc "Channel keys that can start now that a slot is free, in the order they were queued."
  @spec ready(t()) :: {[key()], t()}
  def ready(%__MODULE__{queued: queued} = fetcher) do
    free = @parallel_channels - channels_running(fetcher)
    oldest_first = :lists.reverse(queued)
    {now, later} = Enum.split(oldest_first, max(free, 0))
    {now, %{fetcher | queued: :lists.reverse(later)}}
  end

  @doc "Records a success: the backoff starts again from 5 s."
  @spec succeeded(t()) :: t()
  def succeeded(%__MODULE__{} = fetcher), do: %{fetcher | failures: 0}

  @doc """
  Records that `key` failed with `error` and schedules `:retry_fetches` to the calling process
  (one timer for every failed key).
  """
  @spec failed(t(), key(), term()) :: t()
  def failed(%__MODULE__{} = fetcher, key, error) do
    failures = fetcher.failures + 1
    retrying = Map.put(fetcher.retrying, key, true)

    timer =
      fetcher.retry_timer ||
        Process.send_after(self(), :retry_fetches, delay(failures, error))

    %{fetcher | retrying: retrying, retry_timer: timer, failures: failures}
  end

  @doc "The keys to try again when `:retry_fetches` arrives."
  @spec due(t()) :: {[key()], t()}
  def due(%__MODULE__{retrying: retrying} = fetcher),
    do: {Map.keys(retrying), %{fetcher | retrying: %{}, retry_timer: nil}}

  @doc """
  How long to wait before trying again after the `failures`-th failure in a row: the server's
  `FLOOD_WAIT`, or 5 s doubling up to 5 minutes.

  ## Examples

      iex> alias Telixir.Client.Updates.Fetcher
      iex> Fetcher.delay(1, %Telixir.Error{type: :timeout})
      5000
      iex> Fetcher.delay(3, %Telixir.Error{type: :network})
      20000
      iex> Fetcher.delay(20, %Telixir.Error{type: :network})
      300000
      iex> Fetcher.delay(1, %Telixir.Error{type: :flood_wait, value: 120})
      120000

  """
  @spec delay(pos_integer(), term()) :: pos_integer()
  def delay(_failures, %{type: :flood_wait, value: seconds}) when is_integer(seconds),
    do: max(seconds * 1_000, @base_retry)

  def delay(failures, _error),
    do: min(@base_retry * Integer.pow(2, min(failures - 1, 16)), @max_retry)

  @doc "Stops every request and retry (on logout): late answers are then unknown references."
  @spec cancel(t()) :: t()
  def cancel(%__MODULE__{} = fetcher) do
    _stopped =
      for {ref, {_key, pid}} <- fetcher.running do
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
      end

    _cancelled = fetcher.retry_timer && Process.cancel_timer(fetcher.retry_timer)
    new()
  end

  defp start(fetcher, key, request) do
    %Task{ref: ref, pid: pid} = Task.async(request)
    %{fetcher | running: Map.put(fetcher.running, ref, {key, pid})}
  end

  defp queue(fetcher, key), do: %{fetcher | queued: [key | fetcher.queued]}

  defp running?(fetcher, key),
    do: Enum.any?(fetcher.running, fn {_ref, {running, _pid}} -> running == key end)

  defp channels_running(fetcher),
    do: Enum.count(fetcher.running, fn {_ref, {key, _pid}} -> channel?(key) end)

  defp channel?({:channel, _id}), do: true
  defp channel?(_key), do: false
end
