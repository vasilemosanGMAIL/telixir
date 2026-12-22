defmodule Bench.LoadSoak do
  @moduledoc """
  Repeated healthy / timeout / reconnect / recovery cycles on the **same** accounts, to see
  whether anything is retained across cycles. The e2e benchmark starts fresh accounts for
  every case, so it can't show slow growth.

  After each cycle: requests and ACKs must drain, every account must answer a recovery
  call, and then the whole VM is garbage-collected before taking a snapshot (outside any
  load). Counts that must not grow (processes, ports, session monitors, server connections,
  registry entries, queue sizes) are hard checks. Memory is reported with its trend: a
  least-squares slope over cycles 2..N, since cycle 1 includes one-off warmup growth.
  """

  alias Bench.LoadMetrics, as: Metrics
  alias Bench.LoadRunner, as: Runner
  alias Bench.LoadServer, as: Server

  @silent_timeout 100

  @doc "Runs the soak and returns the report. See `bench/e2e_soak.exs` for options."
  @spec run(keyword()) :: map()
  def run(opts) do
    server = Server.start(opts[:payload_bytes])
    accounts = Runner.start_accounts(server, opts[:accounts], 1024)
    sequence = :atomics.new(1, [])

    try do
      for account <- accounts,
          do: :ok = Runner.invoke(account.client, sequence, server.payload, 5000)

      ctx = %{server: server, accounts: accounts, sequence: sequence, opts: opts}
      baseline = snapshot(ctx, Runner.drain(accounts, 2000))

      cycles =
        for cycle <- 1..opts[:cycles] do
          result = cycle(ctx, cycle)
          if opts[:on_cycle], do: opts[:on_cycle].(result)
          result
        end

      %{baseline: baseline, cycles: cycles, analysis: analyse(baseline, cycles)}
    after
      Runner.stop_accounts(accounts)
      Server.stop(server)
    end
  end

  defp cycle(ctx, number) do
    healthy = phase(ctx, :healthy, ctx.opts[:healthy_ms], 5000)
    silent = phase(ctx, :silent, ctx.opts[:silent_ms], @silent_timeout)
    _drained = Runner.drain(ctx.accounts, 2000)

    reconnect =
      if ctx.opts[:reconnect] do
        :ok = Server.reset_reconnects(ctx.server)
        before = Server.counts(ctx.server).forced_disconnects
        stats = phase(ctx, :reconnect, ctx.opts[:reconnect_ms], 5000)
        Map.put(stats, :forced_disconnects, Server.counts(ctx.server).forced_disconnects - before)
      end

    errors_before = Server.counts(ctx.server).server_errors

    server_error =
      if Keyword.get(ctx.opts, :server_error_ms, 0) > 0,
        do: phase(ctx, :server_error, ctx.opts[:server_error_ms], 5000)

    :ok = Server.mode(ctx.server, :healthy)

    recovered =
      Enum.all?(
        ctx.accounts,
        &(Runner.invoke(&1.client, ctx.sequence, ctx.server.payload, 5000) == :ok)
      )

    queues = Runner.drain(ctx.accounts, 3000)

    %{
      cycle: number,
      healthy: summary(healthy),
      silent: summary(silent),
      reconnect:
        reconnect &&
          Map.put(summary(reconnect), :forced_disconnects, reconnect.forced_disconnects),
      server_error:
        server_error &&
          Map.put(
            summary(server_error),
            :rpc_errors,
            Server.counts(ctx.server).server_errors - errors_before
          ),
      recovered: recovered,
      checks: %{
        healthy_all_ok: healthy.success == healthy.count and healthy.count > 0,
        silent_only_timeouts: silent.success == 0 and Map.keys(silent.errors) == [:timeout],
        reconnect_ok:
          reconnect == nil or
            (reconnect.forced_disconnects == length(ctx.accounts) and reconnect.success > 0 and
               Map.keys(reconnect.errors) == []),
        server_error_ok:
          server_error == nil or
            (server_error.count > 0 and server_error.success == 0 and
               Map.keys(server_error.errors) == [:rpc_error] and
               Server.counts(ctx.server).server_errors - errors_before == server_error.count * 3),
        recovered: recovered
      },
      snapshot: snapshot(ctx, queues)
    }
  end

  # Closed-loop callers, two per account, against the server in `mode`.
  defp phase(ctx, mode, duration_ms, timeout) do
    :ok = Server.mode(ctx.server, mode)
    clients = ctx.accounts |> Enum.map(& &1.client) |> List.to_tuple()
    deadline = now_us() + duration_ms * 1000

    tasks =
      for index <- 0..(ctx.opts[:workers] - 1) do
        client = elem(clients, rem(index, tuple_size(clients)))
        Task.async(fn -> worker(client, ctx, timeout, deadline, Metrics.new()) end)
      end

    stats = Enum.reduce(tasks, Metrics.new(), &Metrics.merge(&2, Task.await(&1, :infinity)))
    stats
  end

  defp worker(client, ctx, timeout, deadline, stats) do
    if now_us() < deadline do
      start = now_us()
      status = Runner.invoke(client, ctx.sequence, ctx.server.payload, timeout)
      worker(client, ctx, timeout, deadline, Metrics.record(stats, status, now_us() - start))
    else
      stats
    end
  end

  defp summary(stats), do: %{calls: stats.count, succeeded: stats.success, errors: stats.errors}

  # --- snapshots -------------------------------------------------------------------------------

  # Whole-VM GC first, so binary and process memory reflect what is still referenced.
  defp snapshot(ctx, queues) do
    Enum.each(Process.list(), &:erlang.garbage_collect/1)
    client_pids = Enum.flat_map(ctx.accounts, &[&1.client, &1.session, &1.storage])
    sessions = Enum.map(ctx.accounts, & &1.session)
    vm = :erlang.memory()

    %{
      queues: queues,
      client_process_bytes: sum_info(client_pids, :memory),
      session_process_bytes: sum_info(sessions, :memory),
      session_monitors: Enum.sum(Enum.map(sessions, &monitor_count/1)),
      session_mailboxes: sum_info(sessions, :message_queue_len),
      vm_total_bytes: vm[:total],
      vm_binary_bytes: vm[:binary],
      vm_process_bytes: vm[:processes],
      vm_ets_bytes: vm[:ets],
      process_count: :erlang.system_info(:process_count),
      port_count: :erlang.system_info(:port_count),
      server_connections: length(Server.handlers(ctx.server)),
      registry_entries: Registry.count(Telixir.Client.Registry),
      binary_holders: binary_holders(ctx)
    }
  end

  # The processes referencing the most off-heap binary bytes, by kind, to explain VM binary
  # memory that isn't attributable to client processes.
  defp binary_holders(ctx) do
    kinds =
      Map.new(
        Enum.flat_map(
          ctx.accounts,
          &[{&1.client, :client}, {&1.session, :session}, {&1.storage, :storage}]
        ) ++
          for(pid <- [ctx.server.acceptor | Server.handlers(ctx.server)], do: {pid, :fake_server})
      )

    Process.list()
    |> Enum.map(fn pid -> {pid, referenced_binary_bytes(pid)} end)
    |> Enum.group_by(fn {pid, _bytes} -> Map.get(kinds, pid) || label(pid) end, &elem(&1, 1))
    |> Enum.map(fn {kind, sizes} ->
      %{kind: inspect(kind), processes: length(sizes), bytes: Enum.sum(sizes)}
    end)
    |> Enum.sort_by(& &1.bytes, :desc)
    |> Enum.take(6)
  end

  defp referenced_binary_bytes(pid) do
    case Process.info(pid, :binary) do
      {:binary, binaries} ->
        binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      nil ->
        0
    end
  end

  defp label(pid) do
    case Process.info(pid, [:registered_name, :initial_call]) do
      [registered_name: name, initial_call: _call] when is_atom(name) and name != [] -> name
      [registered_name: _none, initial_call: call] -> call
      nil -> :exited
    end
  end

  defp monitor_count(pid) do
    case Process.info(pid, :monitors) do
      {:monitors, monitors} -> length(monitors)
      nil -> 0
    end
  end

  defp sum_info(pids, key) do
    Enum.reduce(pids, 0, fn pid, sum ->
      case Process.info(pid, key) do
        {^key, value} -> sum + value
        nil -> sum
      end
    end)
  end

  # --- analysis --------------------------------------------------------------------------------

  @stable [
    :session_monitors,
    :session_mailboxes,
    :process_count,
    :port_count,
    :server_connections,
    :registry_entries
  ]
  @memory [
    :client_process_bytes,
    :session_process_bytes,
    :vm_total_bytes,
    :vm_binary_bytes,
    :vm_process_bytes,
    :vm_ets_bytes
  ]

  defp analyse(baseline, cycles) do
    snapshots = Enum.map(cycles, & &1.snapshot)
    queues_empty = Enum.all?(snapshots, fn s -> Enum.all?(Map.values(s.queues), &(&1 == 0)) end)
    phases_ok = Enum.all?(cycles, fn c -> Enum.all?(Map.values(c.checks)) end)

    stable =
      Map.new(@stable, fn key ->
        values = Enum.map(snapshots, &Map.fetch!(&1, key))

        {key,
         %{
           baseline: Map.fetch!(baseline, key),
           min: Enum.min(values),
           max: Enum.max(values),
           stable: Enum.min(values) == Enum.max(values)
         }}
      end)

    memory =
      Map.new(@memory, fn key ->
        {key, trend(Map.fetch!(baseline, key), Enum.map(snapshots, &Map.fetch!(&1, key)))}
      end)

    %{
      passed: queues_empty and phases_ok and Enum.all?(stable, fn {_key, s} -> s.stable end),
      queues_empty: queues_empty,
      phases_ok: phases_ok,
      stable_counts: stable,
      memory: memory
    }
  end

  defp trend(baseline, values) do
    later = Enum.drop(values, 1)

    %{
      baseline: baseline,
      first_cycle: hd(values),
      last_cycle: List.last(values),
      min: Enum.min(values),
      max: Enum.max(values),
      slope_per_cycle_cycles_2_to_n: slope(later)
    }
  end

  # Least-squares slope of values against their index.
  defp slope(values) when length(values) < 2, do: nil

  defp slope(values) do
    n = length(values)
    xs = Enum.to_list(0..(n - 1))
    mean_x = Enum.sum(xs) / n
    mean_y = Enum.sum(values) / n

    covariance =
      Enum.zip(xs, values) |> Enum.map(fn {x, y} -> (x - mean_x) * (y - mean_y) end) |> Enum.sum()

    variance = xs |> Enum.map(fn x -> (x - mean_x) * (x - mean_x) end) |> Enum.sum()
    covariance / variance
  end

  defp now_us, do: System.monotonic_time(:microsecond)
end
