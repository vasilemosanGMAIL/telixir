defmodule Bench.LoadProfile do
  @moduledoc """
  Profiles the local load harness, separately from timed benchmark runs. Every phase
  starts from the same warmed accounts; none of these numbers are throughput results,
  because the probes themselves slow the VM down (tracing heavily).

    * `msacc` - where scheduler threads spend time (emulator, GC, port I/O, idle)
    * `reductions` - BEAM work split between callers, client processes, fake server and
      instrumentation
    * `per_rpc` - in-process cost of one RPC's client side and server side, one at a time
    * `tprof` - call-time profile grouped by process kind and module (traced, slow)
  """

  alias Bench.LoadMetrics, as: Metrics
  alias Bench.LoadRunner, as: Runner
  alias Bench.LoadServer, as: Server
  alias Telixir.MTProto.EncryptedMessage

  @doc "Runs every phase for `accounts`/`workers` and returns the report map."
  @spec run(keyword()) :: map()
  def run(opts) do
    accounts_count = Keyword.fetch!(opts, :accounts)
    workers = Keyword.fetch!(opts, :workers)
    duration = Keyword.fetch!(opts, :duration_ms)
    payload_bytes = Keyword.fetch!(opts, :payload_bytes)

    server = Server.start(payload_bytes)
    accounts = Runner.start_accounts(server, accounts_count, 1024)
    sequence = :atomics.new(1, [])

    try do
      for account <- accounts,
          do: :ok = Runner.invoke(account.client, sequence, server.payload, 5000)

      _drained = Runner.drain(accounts, 2000)
      ctx = %{server: server, accounts: accounts, sequence: sequence, workers: workers}

      %{
        accounts: accounts_count,
        workers: workers,
        duration_ms: duration,
        payload_bytes: payload_bytes,
        schedulers: :erlang.system_info(:schedulers_online),
        msacc: msacc(ctx, duration),
        reductions: reductions(ctx, duration, Keyword.get(opts, :sample_ms, 25)),
        per_rpc: per_rpc(server, payload_bytes),
        tprof: tprof(ctx, Keyword.get(opts, :tprof_ms, 1500))
      }
    after
      Runner.stop_accounts(accounts)
      Server.stop(server)
    end
  end

  # --- load driver -------------------------------------------------------------------------

  # Closed-loop callers like the benchmark's, without latency metrics. Each worker reports its
  # call count and its own reductions when it stops.
  defp drive(ctx, duration_ms) do
    clients = ctx.accounts |> Enum.map(& &1.client) |> List.to_tuple()
    parent = self()
    deadline = now_us() + duration_ms * 1000

    pids =
      for index <- 0..(ctx.workers - 1) do
        client = elem(clients, rem(index, tuple_size(clients)))

        spawn_link(fn ->
          count = loop(client, ctx, deadline, 0)
          {:reductions, reductions} = Process.info(self(), :reductions)
          send(parent, {:worker_done, self(), count, reductions})
        end)
      end

    start = now_us()

    results =
      for pid <- pids do
        receive do
          {:worker_done, ^pid, count, reductions} -> {count, reductions}
        end
      end

    seconds = (now_us() - start) / 1_000_000
    calls = results |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    caller_reductions = results |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    %{calls: calls, seconds: seconds, caller_reductions: caller_reductions}
  end

  defp loop(client, ctx, deadline, count) do
    if now_us() < deadline do
      :ok = Runner.invoke(client, ctx.sequence, ctx.server.payload, 5000)
      loop(client, ctx, deadline, count + 1)
    else
      count
    end
  end

  # --- msacc ----------------------------------------------------------------------------------

  defp msacc(ctx, duration) do
    :msacc.start()
    load = drive(ctx, duration)
    :msacc.stop()
    stats = :msacc.stats()
    :msacc.reset()

    totals =
      stats
      |> Enum.filter(&(&1[:type] in [:scheduler, :dirty_cpu_scheduler]))
      |> Enum.group_by(& &1[:type], & &1[:counters])
      |> Map.new(fn {type, counters} -> {type, sum_counters(counters)} end)

    %{
      calls_per_second: load.calls / load.seconds,
      note: "measured while msacc counts states; light overhead",
      by_type: Map.new(totals, fn {type, counters} -> {type, shares(counters)} end)
    }
  end

  defp sum_counters(counters),
    do: Enum.reduce(counters, %{}, &Map.merge(&2, &1, fn _k, a, b -> a + b end))

  defp shares(counters) do
    total = counters |> Map.values() |> Enum.sum()
    busy = total - Map.get(counters, :sleep, 0)

    %{
      utilization: busy / total,
      share_of_busy:
        Map.new(Map.delete(counters, :sleep), fn {state, us} -> {state, us / max(busy, 1)} end)
    }
  end

  # --- reductions by process kind ------------------------------------------------------------

  defp reductions(ctx, duration, sample_ms) do
    client_pids = Enum.flat_map(ctx.accounts, &[&1.client, &1.session, &1.storage])
    server_pids = [ctx.server.acceptor | Server.handlers(ctx.server)]
    sessions = Enum.map(ctx.accounts, & &1.session)
    before_client = sum_reductions(client_pids)
    before_server = sum_reductions(server_pids)
    {total_before, _since} = :erlang.statistics(:reductions)
    gc_before = :erlang.statistics(:garbage_collection)
    sampler = Metrics.start_sampler(client_pids, sessions, sample_ms)
    load = drive(ctx, duration)
    {:reductions, sampler_reductions} = Process.info(sampler, :reductions)
    _peak = Metrics.stop_sampler(sampler)
    {total_after, _since} = :erlang.statistics(:reductions)
    gc_after = :erlang.statistics(:garbage_collection)
    client = sum_reductions(client_pids) - before_client
    server = sum_reductions(server_pids) - before_server
    total = total_after - total_before
    other = total - client - server - load.caller_reductions - sampler_reductions
    per_call = fn value -> value / max(load.calls, 1) end

    %{
      calls_per_second: load.calls / load.seconds,
      per_rpc: %{
        callers: per_call.(load.caller_reductions),
        client_processes: per_call.(client),
        fake_server: per_call.(server),
        memory_sampler: per_call.(sampler_reductions),
        other: per_call.(other),
        total: per_call.(total)
      },
      gc_per_rpc: %{
        collections: (elem(gc_after, 0) - elem(gc_before, 0)) / max(load.calls, 1),
        words_reclaimed: (elem(gc_after, 1) - elem(gc_before, 1)) / max(load.calls, 1)
      }
    }
  end

  defp sum_reductions(pids) do
    Enum.reduce(pids, 0, fn pid, sum ->
      case Process.info(pid, :reductions) do
        {:reductions, value} -> sum + value
        nil -> sum
      end
    end)
  end

  # --- per-RPC work, one process, no concurrency -----------------------------------------------

  # Client side: caller encodes and decodes, session encrypts the request and decrypts the
  # answer. Server side: decrypt request, decode, build and encode the answer, encrypt it.
  defp per_rpc(server, payload_bytes) do
    key = server.auth.auth_key
    header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}
    request = %{_: :"help.getAppConfig", hash: 1}

    request_packet =
      key
      |> EncryptedMessage.encrypt(header, Telixir.TL.Api.encode(request), :client)
      |> IO.iodata_to_binary()

    payload = :binary.copy("x", payload_bytes)

    result =
      Telixir.TL.Api.encode(%{_: :"help.appConfig", hash: 1, config: %{_: :jsonString, value: payload}})

    answer_body = [<<0xF35C6D01::little-32, 4::little-64>>, result]

    answer_packet =
      key
      |> EncryptedMessage.encrypt(%{header | msg_id: 5}, answer_body, :server)
      |> IO.iodata_to_binary()

    client = fn ->
      body = Telixir.TL.Api.encode(request)
      _out = EncryptedMessage.encrypt(key, header, body, :client)
      {:ok, message} = EncryptedMessage.decrypt(key, answer_packet, :server)
      <<_rpc::binary-12, bytes::binary>> = message.body
      {:ok, _value} = Telixir.TL.Api.decode_result(request, bytes)
    end

    server_side = fn ->
      {:ok, message} = EncryptedMessage.decrypt(key, request_packet, :client)
      %{hash: hash} = Telixir.TL.Api.decode!(message.body)

      encoded =
        Telixir.TL.Api.encode(%{
          _: :"help.appConfig",
          hash: hash,
          config: %{_: :jsonString, value: payload}
        })

      body = [<<0xF35C6D01::little-32, 4::little-64>>, encoded]
      EncryptedMessage.encrypt(key, %{header | msg_id: 5}, body, :server)
    end

    %{client_side: cost(client), server_side: cost(server_side)}
  end

  defp cost(fun) do
    for _warmup <- 1..2000, do: fun.()
    :erlang.garbage_collect()
    {:reductions, reductions_before} = Process.info(self(), :reductions)
    {us, _ok} = :timer.tc(fn -> for _index <- 1..20_000, do: fun.() end)
    {:reductions, reductions_after} = Process.info(self(), :reductions)

    %{
      us_per_call: us / 20_000,
      reductions_per_call: (reductions_after - reductions_before) / 20_000
    }
  end

  # --- tprof call-time profile ----------------------------------------------------------------

  defp tprof(ctx, duration) do
    groups = process_groups(ctx)
    :tprof.start(%{type: :call_time})
    _traced = :tprof.enable_trace(:all)
    _patterns = :tprof.set_pattern(:_, :_, :_)
    load = drive(ctx, duration)
    _untraced = :tprof.disable_trace(:all)
    sample = :tprof.collect()
    :tprof.stop()
    by_process = :tprof.inspect(sample, :process, :measurement)

    grouped =
      by_process
      |> Map.delete(:all)
      |> Enum.reduce(%{}, fn {pid, {_type, _total, entries}}, acc ->
        group = Map.get(groups, pid, :callers_and_other)
        Map.update(acc, group, entries, &(&1 ++ entries))
      end)

    # Entries are {module, {function, arity}, calls, time, per_call, percent}.
    total_time = grouped |> Map.values() |> List.flatten() |> Enum.map(&elem(&1, 3)) |> Enum.sum()

    %{
      traced_calls: load.calls,
      note: "call-time tracing slows everything down; read shares, not absolute speed",
      groups:
        Map.new(grouped, fn {group, entries} ->
          time = entries |> Enum.map(&elem(&1, 3)) |> Enum.sum()

          summary = %{
            share: time / max(total_time, 1),
            top_modules: top_modules(entries, time),
            top_functions: top_functions(entries, time)
          }

          {group, summary}
        end)
    }
  end

  defp process_groups(ctx) do
    client =
      for a <- ctx.accounts,
          pid <- [a.client, a.storage],
          into: %{},
          do: {pid, :client_genserver_and_storage}

    sessions = for a <- ctx.accounts, into: %{}, do: {a.session, :sessions}

    server =
      for pid <- [ctx.server.acceptor | Server.handlers(ctx.server)],
          into: %{},
          do: {pid, :fake_server}

    client |> Map.merge(sessions) |> Map.merge(server)
  end

  defp top_modules(entries, group_time) do
    entries
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 3))
    |> Enum.map(fn {module, times} -> {module, Enum.sum(times)} end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(8)
    |> Enum.map(fn {module, time} ->
      %{module: inspect(module), share: time / max(group_time, 1)}
    end)
  end

  defp top_functions(entries, group_time) do
    entries
    |> Enum.group_by(
      fn entry -> {elem(entry, 0), elem(entry, 1)} end,
      &{elem(&1, 2), elem(&1, 3)}
    )
    |> Enum.map(fn {{module, {function, arity}}, rows} ->
      calls = rows |> Enum.map(&elem(&1, 0)) |> Enum.sum()
      time = rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      %{
        function: "#{inspect(module)}.#{function}/#{arity}",
        calls: calls,
        share: time / max(group_time, 1)
      }
    end)
    |> Enum.sort_by(& &1.share, :desc)
    |> Enum.take(15)
  end

  defp now_us, do: System.monotonic_time(:microsecond)
end
