defmodule Telixir.Client.PeerSaverTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Telixir.Client.PeerSaver

  # A storage that reports each save to the test and waits until told to finish it.
  defmodule Gated do
    @moduledoc false
    @behaviour Telixir.Storage

    @impl Telixir.Storage
    def init(test: test), do: {:ok, test}
    @impl Telixir.Storage
    def load(_test), do: {:ok, nil}
    @impl Telixir.Storage
    def save(_test, _data), do: :ok
    @impl Telixir.Storage
    def load_peers(_test), do: {:ok, []}
    @impl Telixir.Storage
    def clear_peers(_test), do: :ok

    @impl Telixir.Storage
    def put_peers(_test, [%{id: :crash}]), do: raise(ArgumentError, "+31600000000")
    def put_peers(_test, [%{id: :throw}]), do: throw({:phone, "+31600000001"})

    def put_peers(test, peers) do
      send(test, {:saving, self(), Enum.map(peers, & &1.id)})

      receive do
        :finish -> :ok
      end
    end
  end

  defp storage, do: {Gated, self()}
  defp peer(id), do: %{type: :user, id: id}

  defp down(saver) do
    {ref, _pid} = saver.running

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> PeerSaver.done(saver, storage(), ref)
    end
  end

  test "saves one at a time, and what waited goes together, in order" do
    one = PeerSaver.put(PeerSaver.new(), storage(), [peer(1)], nil)
    assert_receive {:saving, first, [1]}

    two = PeerSaver.put(one, storage(), [peer(2)], nil)
    saver = PeerSaver.put(two, storage(), [peer(3)], nil)
    refute_receive {:saving, _pid, _ids}, 50

    send(first, :finish)
    {:ok, saving} = down(saver)
    assert_receive {:saving, second, [2, 3]}

    send(second, :finish)
    assert {:ok, %PeerSaver{running: nil, pending: []}} = down(saving)
    assert PeerSaver.done(saving, storage(), make_ref()) == :error
  end

  test "a waiter gets :ok once its peers are written; drain answers the rest" do
    ref = make_ref()
    saver = PeerSaver.put(PeerSaver.new(), storage(), [peer(1)], {self(), ref})
    assert_receive {:saving, first, [1]}
    refute_received {^ref, :ok}

    later = make_ref()
    both = PeerSaver.put(saver, storage(), [peer(2)], {self(), later})
    send(first, :finish)
    assert %PeerSaver{running: nil} = PeerSaver.drain(both)
    assert_received {^ref, :ok}
    assert_received {^later, :ok}
    refute_received {:saving, _pid, [2]}
  end

  test "a crashing save is logged without what it held" do
    log =
      capture_log(fn ->
        saver = PeerSaver.put(PeerSaver.new(), storage(), [%{id: :crash}], nil)
        assert {:ok, %PeerSaver{running: nil}} = down(saver)
      end)

    assert log =~ "saving the peer cache crashed (ArgumentError)"
    refute log =~ "+31600000000"
  end

  test "a save that throws is logged without what it held; the next save runs" do
    log =
      capture_log(fn ->
        saver = PeerSaver.put(PeerSaver.new(), storage(), [%{id: :throw}], nil)
        {:ok, after_throw} = down(saver)
        assert %PeerSaver{running: nil} = after_throw

        next = PeerSaver.put(after_throw, storage(), [peer(4)], nil)
        assert_receive {:saving, pid, [4]}
        send(pid, :finish)
        assert {:ok, %PeerSaver{running: nil, pending: []}} = down(next)
      end)

    assert log =~ "saving the peer cache crashed (throw)"
    refute log =~ "+31600000001"
  end
end
