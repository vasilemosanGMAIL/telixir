# Standalone benchmark regression checks: mix run bench/load_test.exs
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)
Code.require_file("support/load_soak.exs", __DIR__)
ExUnit.start()

defmodule Bench.LoadTest do
  use ExUnit.Case, async: true

  alias Bench.LoadMetrics, as: Metrics
  alias Bench.LoadRunner, as: Runner
  alias Bench.LoadServer, as: Server

  test "latency percentiles use nearest rank and do not mix failed and successful calls" do
    a = Metrics.new() |> Metrics.record(:ok, 12) |> Metrics.record(:timeout, 100_001)
    b = Metrics.new() |> Metrics.record(:ok, 34) |> Metrics.record(:overloaded, 5)
    stats = Metrics.merge(a, b)
    summary = Metrics.summarize(stats, 2)
    assert summary.completed == 4
    assert summary.succeeded == 2
    assert summary.completed_per_second == 2
    assert summary.successful_per_second == 1
    assert summary.errors == %{timeout: 1, overloaded: 1}
    assert summary.successful_latency_ms == %{p50: 0.012, p95: 0.034, p99: 0.034, max: 0.034}
    assert summary.all_latency_ms.p50 == 0.012
    assert summary.all_latency_ms.p99 == 110.0
    assert Metrics.percentile(%{}, 0.99) == nil
  end

  test "histogram storage is bounded by buckets rather than number of calls" do
    stats =
      Enum.reduce(1..10_000, Metrics.new(), fn _index, acc -> Metrics.record(acc, :ok, 125) end)

    assert stats.count == 10_000
    assert stats.all == %{130 => 10_000}
    assert map_size(stats.successful) == 1
  end

  test "healthy, timeout, reconnect and overload runs recover and clean up" do
    before_count = Registry.count(Telixir.Client.Registry)

    for spec <-
          Runner.cases()
          |> Enum.filter(&(&1.name in ["healthy_shared", "timeouts", "reconnect", "overload"])) do
      result = Runner.run_case(spec, duration_ms: 150, payload_bytes: 256, sample_ms: 10)
      assert result.checks.passed, inspect(result.checks)
      assert result.completed > 0
      assert result.memory.sampled.sample_count > 0

      assert result.queues_after_recovery == %{
               pending: 0,
               queued: 0,
               callers: 0,
               waiting: 0,
               acks: 0
             }

      assert result.recovery_probe_ms >= 0
      assert Registry.count(Telixir.Client.Registry) == before_count

      if spec.mode == :healthy do
        assert result.server.received == result.completed
        assert result.server.answered == result.succeeded
      end
    end
  end

  test "upload parts are checked byte for byte and only run when named" do
    refute Enum.any?(Runner.cases(), &(&1.request == :upload))
    [spec] = Enum.filter(Runner.optional_cases(), &(&1.name == "upload_single"))

    result = Runner.run_case(spec, duration_ms: 150, part_bytes: 8192, sample_ms: 10)
    assert result.checks.passed, inspect(result.checks)
    assert result.succeeded > 0
    assert result.server.answered == result.succeeded

    server = Server.start(256, 8192)
    [account] = Runner.start_accounts(server, 1, 16)
    sequence = :atomics.new(1, [])

    try do
      assert Runner.invoke_upload(account.client, sequence, server.part, 5000) == :ok
      corrupted = :crypto.exor(server.part, <<1, 0::size(8191 * 8)>>)
      assert Runner.invoke_upload(account.client, sequence, corrupted, 5000) == :bad_reply
      assert Runner.invoke_upload(account.client, sequence, <<0::8192>>, 5000) == :bad_reply
    after
      Runner.stop_accounts([account])
      Server.stop(server)
    end
  end

  test "the soak reuses the same accounts across cycles and keeps resource counts stable" do
    before_count = Registry.count(Telixir.Client.Registry)

    report =
      Bench.LoadSoak.run(
        cycles: 3,
        accounts: 2,
        workers: 4,
        healthy_ms: 150,
        silent_ms: 150,
        reconnect_ms: 1500,
        reconnect: true,
        server_error_ms: 100,
        payload_bytes: 256
      )

    assert report.analysis.passed, inspect(report.analysis)
    assert length(report.cycles) == 3

    for cycle <- report.cycles do
      assert cycle.server_error.errors == %{rpc_error: cycle.server_error.calls}
      assert cycle.server_error.rpc_errors == cycle.server_error.calls * 3
      assert cycle.reconnect.forced_disconnects == 2
      assert cycle.silent.errors |> Map.keys() == [:timeout]
      assert Enum.all?(Map.values(cycle.snapshot.queues), &(&1 == 0))
    end

    assert report.analysis.stable_counts.session_monitors.max == 0
    assert Registry.count(Telixir.Client.Registry) == before_count
  end
end
