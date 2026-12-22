defmodule Telixir.Test.Fake.WatchersTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake.Watchers

  defp idle do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  test "watch/2 adds a pid once" do
    pid = idle()
    once = Watchers.watch(Watchers.new(), pid)
    assert %{^pid => ref} = once
    assert is_reference(ref)
    assert Watchers.watch(once, pid) == once
    send(pid, :stop)
  end

  test "unwatch/2 of a pid that isn't watched changes nothing" do
    watched = Watchers.watch(Watchers.new(), self())
    stranger = idle()
    assert Watchers.unwatch(watched, stranger) == watched
    send(stranger, :stop)
  end

  test "unwatch/2 demonitors, and flushes a :DOWN already received" do
    pid = idle()
    %{^pid => ref} = watched = Watchers.watch(Watchers.new(), pid)
    probe = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^probe, :process, ^pid, _reason}

    assert Watchers.unwatch(watched, pid) == %{}
    refute_received {:DOWN, ^ref, :process, _pid, _reason}
  end

  test "down/2 drops a watcher" do
    pid = idle()
    watched = Watchers.watch(Watchers.new(), pid)
    assert Watchers.down(watched, pid) == %{}
    send(pid, :stop)
  end

  test "notify/1 tells every watcher, and is :ok with none" do
    assert :ok = Watchers.notify(Watchers.new())
    refute_received :telixir_fake_changed

    watched = Watchers.watch(Watchers.new(), self())
    assert :ok = Watchers.notify(watched)
    assert_received :telixir_fake_changed
  end
end
