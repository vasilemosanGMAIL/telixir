# Deterministic fault probes alongside real encrypted RPC traffic, before a long soak.
# MIX_ENV=test mix run bench/resilience_faults.exs [output-directory]
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)

defmodule Bench.CrashingHandler do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{id: id}, counters) do
    :counters.add(counters, 1, 1)

    if rem(id, 50) == 0 do
      :counters.add(counters, 2, 1)
      raise "synthetic handler failure"
    end

    :counters.add(counters, 3, 1)
    :ok
  end
end

defmodule Bench.ResilienceFaults do
  @moduledoc false
  alias Bench.LoadRunner, as: Runner
  alias Bench.LoadServer, as: Server

  @spec run() :: map()
  def run do
    server = Server.start(1024)
    accounts = Runner.start_accounts(server, 16, 1024)
    sequence = :atomics.new(1, [])
    [victim | others] = accounts
    {:ok, _pid, entry} = Telixir.Client.Lookup.lookup(victim.account)
    name = entry.name
    counts = :counters.new(3, [])
    {:ok, handler} = Bench.CrashingHandler.start_link(client: name, arg: counts, max_queue: 1024)

    try do
      :ok = Server.mode(server, :silent)

      pending =
        for _index <- 1..16,
            do: Task.async(fn -> Runner.invoke(victim.client, sequence, server.payload, 5000) end)

      await(fn -> elem(:sys.get_state(victim.session), 1).pending |> map_size() == 16 end)
      :ok = Server.mode(server, :healthy)

      # Each unaffected account must complete a call before we kill the victim.
      ready = :atomics.new(1, [])
      deadline = System.monotonic_time(:millisecond) + 3000

      traffic =
        for account <- others,
            do:
              Task.async(fn ->
                traffic(account.client, sequence, server.payload, ready, deadline, 0)
              end)

      await(fn -> :atomics.get(ready, 1) >= length(others) end)
      Process.exit(victim.session, :kill)

      # Exercise the public handler path, including queued updates after each exception.
      for id <- 1..1000 do
        raw =
          Telixir.TL.Defaults.object(:message,
            id: id,
            peer_id: %{_: :peerUser, user_id: rem(id, 8) + 100},
            message: "synthetic"
          )

        update = %{_: :updateNewMessage, message: raw, pts: 0, pts_count: 1}
        Telixir.Client.Subscribers.deliver(name, [{update, %{users: [], chats: []}}])
      end

      statuses = Enum.map(pending, &Task.await(&1, 6000))
      await(fn -> :counters.get(counts, 1) == 1000 end)

      await(fn ->
        Enum.all?(:sys.get_state(handler).chats, fn {_key, chat} ->
          not chat.busy? and chat.size == 0
        end)
      end)

      calls = Enum.map(traffic, &Task.await(&1, 6000))
      {:ok, client, new_entry} = await_client(victim.account, victim.client)
      :ok = Runner.invoke(victim.account, sequence, server.payload, 5000)
      refreshed = [%{victim | client: client, session: new_entry.session} | others]
      queues = Runner.drain(refreshed, 3000)

      checks = %{
        interrupted_calls_return_network: Enum.all?(statuses, &(&1 == :network)),
        unaffected_traffic_succeeds: Enum.all?(calls, &(&1 > 0)),
        client_and_session_replaced:
          client != victim.client and new_entry.session != victim.session,
        handler_attempted_every_update: :counters.get(counts, 1) == 1000,
        handler_crashes: :counters.get(counts, 2) == 20,
        handler_continues: :counters.get(counts, 3) == 980,
        queues_drained: Enum.all?(Map.values(queues), &(&1 == 0))
      }

      %{
        checks: checks,
        passed: Enum.all?(Map.values(checks)),
        interrupted: Enum.frequencies(statuses),
        unaffected_calls: Enum.sum(calls),
        queues: queues
      }
    after
      GenServer.stop(handler)
      # Look up the replacement: the old client's/session's pids are intentionally stale.
      for account <- accounts, do: Supervisor.stop(account.account)
      for account <- accounts, do: Agent.stop(account.storage)
      Server.stop(server)
    end
  end

  defp traffic(client, sequence, payload, ready, deadline, count) do
    if System.monotonic_time(:millisecond) < deadline do
      :ok = Runner.invoke(client, sequence, payload, 5000)
      if count == 0, do: :atomics.add(ready, 1, 1)
      traffic(client, sequence, payload, ready, deadline, count + 1)
    else
      count
    end
  end

  defp await_client(account, previous) do
    await(fn ->
      case Telixir.Client.Lookup.lookup(account) do
        {:ok, client, %{session: _session}} when client != previous -> true
        _not_ready -> false
      end
    end)

    Telixir.Client.Lookup.lookup(account)
  end

  defp await(predicate, attempts \\ 500)
  defp await(_predicate, 0), do: raise("fault probe did not settle in 5 seconds")

  defp await(predicate, attempts) do
    if predicate.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          await(predicate, attempts - 1)
        )
  end
end

output = List.first(System.argv()) || "bench/results/resilience_faults"
File.mkdir_p!(output)
report = Bench.ResilienceFaults.run()
File.write!(Path.join(output, "faults.json"), JSON.encode!(report))
IO.puts(JSON.encode!(report))
unless report.passed, do: raise("resilience fault probes failed")
