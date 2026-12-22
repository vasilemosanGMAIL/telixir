defmodule Telixir.UpdatesFetcherTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Updates.Fetcher

  doctest Telixir.Client.Updates.Fetcher

  defp answer(value), do: fn -> value end

  defp blocked do
    fn ->
      receive do
        :never -> :ok
      end
    end
  end

  test "runs a key once at a time and hands back its answer" do
    fetcher = Fetcher.run(Fetcher.new(), :common, answer({:ok, :done}))
    assert Fetcher.busy?(fetcher)
    assert Fetcher.run(fetcher, :common, answer({:ok, :again})) == fetcher

    assert_receive {ref, {:ok, :done}}
    Process.demonitor(ref, [:flush])
    assert {:ok, :common, idle} = Fetcher.finished(fetcher, ref)
    refute Fetcher.busy?(idle)
    assert Fetcher.finished(idle, ref) == :error
  end

  test "runs at most four channels at once; the rest wait in order" do
    # Tasks are linked to their starter; the engine traps exits too.
    Process.flag(:trap_exit, true)

    fetcher =
      Enum.reduce(1..6, Fetcher.new(), fn id, acc ->
        Fetcher.run(acc, {:channel, id}, blocked())
      end)

    assert map_size(fetcher.running) == 4
    assert fetcher.queued == [{:channel, 6}, {:channel, 5}]
    assert Fetcher.run(fetcher, {:channel, 5}, blocked()) == fetcher

    # The common difference isn't a channel: it runs regardless.
    with_common = Fetcher.run(fetcher, :common, blocked())
    assert map_size(with_common.running) == 5

    [{ref, {{:channel, _id}, _pid}} | _rest] = Enum.to_list(fetcher.running)
    {:ok, {:channel, _done}, freed} = Fetcher.finished(fetcher, ref)
    assert {[{:channel, 5}], %{queued: [{:channel, 6}]}} = Fetcher.ready(freed)

    cancelled = Fetcher.cancel(fetcher)
    refute Fetcher.busy?(cancelled)
  end

  test "failures share one retry timer, and success resets the backoff" do
    failed = Fetcher.failed(Fetcher.new(), :common, %Telixir.Error{type: :flood_wait, value: 0})
    both = Fetcher.failed(failed, {:channel, 1}, %Telixir.Error{type: :network})
    assert both.retry_timer == failed.retry_timer
    assert both.failures == 2

    assert {keys, due} = Fetcher.due(both)
    assert Process.cancel_timer(both.retry_timer) > 0
    assert Enum.sort(keys) == [:common, {:channel, 1}]
    assert due.retry_timer == nil
    assert Fetcher.succeeded(due).failures == 0
  end

  test "a cancelled timer doesn't fire" do
    failed = Fetcher.failed(Fetcher.new(), :state, %Telixir.Error{type: :network})
    %Fetcher{retry_timer: nil} = Fetcher.cancel(failed)
    refute_receive :retry_fetches, 100
  end
end
