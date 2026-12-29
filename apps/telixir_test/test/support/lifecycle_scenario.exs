# Run only in a child VM: the intentional test/hook failures must reach ExUnit's runner.
ExUnit.start(autorun: false)
Code.require_file("../test_helper.exs", __DIR__)

ExUnit.configure(
  autorun: false,
  seed: 0,
  max_cases: 1,
  colors: [enabled: false],
  formatters: [ExUnit.CLIFormatter, Telixir.Test.TimeProfile]
)

Process.register(self(), :lifecycle_probe_owner)

defmodule Telixir.Test.LifecycleScenario.Lock do
  @moduledoc false

  alias Telixir.Test.Suite

  @doc "The run's lock files of the account's session."
  @spec files() :: [String.t()]
  def files do
    dir = Suite.get(:dir)
    names = File.ls!(dir)
    Enum.filter(names, &String.starts_with?(&1, "agent.session.lock-"))
  end
end

defmodule Telixir.Test.LifecycleScenario.Failing do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 0,
    cleanup: true

  alias Telixir.Test.Case
  alias Telixir.Test.Chat

  test "failure still runs the hook and reports both errors", %{chat: chat} do
    parent = Process.whereis(:lifecycle_probe_owner)
    owner = self()

    Case.on_exit_chat(chat, fn fresh ->
      send!(fresh, "/cancel")
      assert_reply(fresh, "Nothing to cancel")
      ids = Chat.message_ids(fresh)
      send(parent, {:hook_completed, owner, fresh.conversation.pid, fresh.log, ids})
      raise "intentional teardown failure"
    end)

    flunk("intentional body failure")
  end

  test "a hook error fails an otherwise passing test", %{chat: chat} do
    Case.on_exit_chat(chat, fn _fresh -> raise "standalone teardown failure" end)
    :ok
  end
end

defmodule Telixir.Test.LifecycleScenario.First do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 1_000

  alias Telixir.Test.LifecycleScenario.Lock

  test "first account client", %{chat: chat} do
    send!(chat, "silent")
    parent = Process.whereis(:lifecycle_probe_owner)
    reservations = :sys.get_state(Telixir.Test.Pacer)
    slot = Map.fetch!(reservations, chat.pace_key)
    send(parent, {:locked, Lock.files()})
    send(parent, {:paced, chat.pace_key, slot, System.monotonic_time(:millisecond)})
  end
end

defmodule Telixir.Test.LifecycleScenario.Second do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 1_000

  alias Telixir.Test.LifecycleScenario.Lock

  test "second account client", %{chat: chat} do
    send!(chat, "silent")
    parent = Process.whereis(:lifecycle_probe_owner)
    reservations = :sys.get_state(Telixir.Test.Pacer)
    slot = Map.fetch!(reservations, chat.pace_key)
    send(parent, {:locked, Lock.files()})
    send(parent, {:paced, chat.pace_key, slot, System.monotonic_time(:millisecond)})
  end
end

import ExUnit.Assertions
result = ExUnit.run()
assert result.failures == 2
assert result.total == 4

receive do
  {:hook_completed, owner, conversation, log, ids} ->
    for pid <- [owner, conversation, log] do
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :noproc}
    end

    assert length(ids) == 2
    fake = Telixir.Test.Suite.get(:agent)
    deleted = for request <- FakeTelegram.deleted(fake), id <- request.id, do: id
    assert Enum.all?(ids, &(&1 in deleted))
after
  2_000 -> flunk("the exit hook did not finish")
end

points =
  for _index <- 1..2 do
    receive do
      {:paced, key, slot, timestamp} -> {timestamp, key, slot}
    after
      2_000 -> flunk("a pacing module did not run")
    end
  end

[{_first, key, first_slot}, {second, key, _second_slot}] = Enum.sort(points)
assert second >= first_slot + 1_000
# One lock for the whole run, not one per module, given back at its end.
locks =
  for _index <- 1..2 do
    receive do
      {:locked, files} -> files
    after
      2_000 -> flunk("a module did not report its lock")
    end
  end

assert [[file], [file]] = locks
assert :sys.get_state(Telixir.Test.SessionLock).locks == %{}
Mix.shell().info("LIFECYCLE_SCENARIO_OK")
