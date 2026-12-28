defmodule Telixir.Test.Pacer do
  @moduledoc false
  use GenServer

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, %{}, opts)

  @doc false
  @spec wait({account :: term(), chat_id :: integer()} | nil, non_neg_integer()) :: :ok
  def wait(_key, 0), do: :ok

  def wait({account, _chat_id} = key, pace) do
    started = System.monotonic_time()
    wait = GenServer.call(__MODULE__, {:reserve, key, pace})
    if wait > 0, do: Process.sleep(wait)
    duration = System.monotonic_time() - started
    meta = %{account: account, pace: pace}
    :telemetry.execute([:telixir_test, :pace, :stop], %{duration: duration}, meta)
  end

  @impl GenServer
  def init(state), do: {:ok, state}

  @impl GenServer
  def handle_call({:reserve, key, pace}, _from, state) do
    now = System.monotonic_time(:millisecond)
    slot = next_slot(Map.get(state, key), now, pace)
    # Retain one slot per account/peer until application shutdown. Expiring history would
    # forget a send that a later, larger pace must still take into account.
    {:reply, slot - now, Map.put(state, key, slot)}
  end

  defp next_slot(nil, now, _pace), do: now
  defp next_slot(previous, now, pace), do: max(now, previous + pace)
end
