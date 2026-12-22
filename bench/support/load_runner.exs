defmodule Bench.LoadRunner do
  @moduledoc "Closed-loop Telixir.invoke load scenarios, with separate load and recovery measurements."

  alias Bench.LoadMetrics, as: Metrics
  alias Bench.LoadServer, as: Server

  @doc "Default concurrency sweep and fault cases (`help.getAppConfig` calls)."
  @spec cases() :: [map()]
  def cases do
    for {name, mode, accounts, workers, limit} <- [
          {"healthy_single", :healthy, 1, 1, 1024},
          {"healthy_shared", :healthy, 1, 16, 1024},
          {"healthy_accounts", :healthy, 16, 16, 1024},
          {"healthy_busy", :healthy, 16, 64, 1024},
          {"timeouts", :silent, 16, 64, 1024},
          {"reconnect", :reconnect, 16, 64, 1024},
          {"overload", :silent, 1, 64, 8}
        ],
        do: spec(name, mode, accounts, workers, limit, :app_config)
  end

  @doc """
  Cases that only run when named with `--scenario`: `upload.saveFilePart` calls carrying a
  `--part-bytes` file part (512 KiB by default) that the server checks byte for byte. The
  client encrypts large messages and the server only decrypts them.
  """
  @spec optional_cases() :: [map()]
  def optional_cases do
    [
      spec("upload_single", :healthy, 1, 1, 1024, :upload),
      spec("upload_accounts", :healthy, 16, 16, 1024, :upload)
    ]
  end

  defp spec(name, mode, accounts, workers, limit, request) do
    %{
      name: name,
      mode: mode,
      accounts: accounts,
      workers: workers,
      max_pending: limit,
      request: request
    }
  end

  @doc "Runs one isolated case, checks recovery, and closes all owned resources."
  @spec run_case(map(), keyword()) :: map()
  def run_case(spec, opts) do
    server =
      Server.start(
        Keyword.get(opts, :payload_bytes, 1024),
        Keyword.get(opts, :part_bytes, 524_288)
      )

    accounts = start_accounts(server, spec.accounts, spec.max_pending)
    sessions = Enum.map(accounts, & &1.session)
    pids = Enum.flat_map(accounts, &[&1.client, &1.session, &1.storage])
    sequence = :atomics.new(1, [])

    try do
      Enum.each(accounts, fn account ->
        :ok = invoke(account.client, sequence, server.payload, 5000)
      end)

      warm_queues = drain(accounts, 2000)
      unless Enum.all?(Map.values(warm_queues), &(&1 == 0)), do: raise("warmup did not drain")
      collect(pids)
      before_load = Metrics.memory(pids, sessions)
      server_before = Server.counts(server)
      :ok = Server.mode(server, spec.mode)
      sampler = Metrics.start_sampler(pids, sessions, Keyword.get(opts, :sample_ms, 25))
      gc_before = :erlang.statistics(:garbage_collection)
      {stats, seconds} = load(accounts, spec, server, sequence, opts)
      sampled = Metrics.stop_sampler(sampler)
      gc_after = :erlang.statistics(:garbage_collection)
      drained = drain(accounts, 2000)
      after_load = Metrics.memory(pids, sessions)

      during_load =
        Map.merge(Server.counts(server), server_before, fn _key, current, previous ->
          current - previous
        end)

      :ok = Server.mode(server, :healthy)
      recovery_start = now_us()

      probes =
        Task.async_stream(
          accounts,
          fn account ->
            invoke(account.client, sequence, server.payload, 5000)
          end,
          max_concurrency: spec.accounts,
          timeout: 6000
        )
        |> Enum.to_list()

      recovery_ms = (now_us() - recovery_start) / 1000
      recovered = Enum.all?(probes, &(&1 == {:ok, :ok}))
      final_drain = drain(accounts, 2000)
      collect(pids)
      recovered_memory = Metrics.memory(pids, sessions)
      checks = checks(spec, stats, drained, final_drain, recovered, during_load)

      Map.merge(Metrics.summarize(stats, seconds), %{
        scenario: spec.name,
        accounts: spec.accounts,
        workers: spec.workers,
        max_pending: spec.max_pending,
        measured_seconds: seconds,
        requested_duration_ms: Keyword.get(opts, :duration_ms, 2000),
        server: during_load,
        recovery_probe_ms: recovery_ms,
        checks: checks,
        queues_after_load: drained,
        queues_after_recovery: final_drain,
        memory: %{
          before_load: before_load,
          sampled: sampled,
          after_load: after_load,
          after_recovery_and_gc: recovered_memory
        },
        vm_gc: %{
          collections: elem(gc_after, 0) - elem(gc_before, 0),
          reclaimed_words: elem(gc_after, 1) - elem(gc_before, 1)
        }
      })
    after
      stop_accounts(accounts)
      Server.stop(server)
    end
  end

  # `--scenario name` (repeatable) runs only those cases, e.g. for paired A/B comparisons.
  # Optional cases run only when named.
  defp selected_cases(opts) do
    case Keyword.get_values(opts, :scenario) do
      [] -> cases()
      names -> for spec <- cases() ++ optional_cases(), spec.name in names, do: spec
    end
  end

  @doc "Stops the clients, sessions and storage agents started by `start_accounts/3`."
  @spec stop_accounts([map()]) :: :ok
  def stop_accounts(accounts) do
    Enum.each(accounts, fn account ->
      # The account supervisor stops the client and its updates engine.
      stop(account.account, &Supervisor.stop/1)
      stop(account.session, &:gen_statem.stop/1)
      stop(account.storage, &Agent.stop/1)
    end)
  end

  @doc "Runs trials, writing JSON and a Markdown summary. Fails if correctness checks fail."
  @spec main([String.t()]) :: :ok
  def main(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          duration_ms: :integer,
          trials: :integer,
          payload_bytes: :integer,
          sample_ms: :integer,
          part_bytes: :integer,
          output: :string,
          scenario: :keep
        ]
      )

    if rest != [] or invalid != [], do: raise(ArgumentError, "unknown load benchmark arguments")

    opts =
      Keyword.merge(
        [duration_ms: 2000, trials: 3, payload_bytes: 1024, sample_ms: 25, part_bytes: 524_288],
        opts
      )

    for key <- [:duration_ms, :trials, :payload_bytes, :sample_ms, :part_bytes] do
      unless opts[key] > 0, do: raise(ArgumentError, "#{key} must be positive")
    end

    unless opts[:payload_bytes] <= 1024 * 1024,
      do: raise(ArgumentError, "payload_bytes must be at most 1 MiB")

    # Telegram's rule for upload.saveFilePart: divisible by 1 KiB, at most 512 KiB.
    unless rem(opts[:part_bytes], 1024) == 0 and opts[:part_bytes] <= 524_288,
      do: raise(ArgumentError, "part_bytes must be a multiple of 1024, at most 512 KiB")

    known = Enum.map(cases() ++ optional_cases(), & &1.name)

    for name <- Keyword.get_values(opts, :scenario),
        name not in known,
        do: raise(ArgumentError, "unknown scenario #{name}")

    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
    output = Keyword.get(opts, :output, "bench/results/e2e_load/#{stamp}")
    File.mkdir_p!(output)

    results =
      for trial <- 1..opts[:trials], spec <- selected_cases(opts) do
        IO.puts(
          "Trial #{trial}/#{opts[:trials]}: #{spec.name}, #{spec.accounts} accounts, #{spec.workers} callers"
        )

        result = run_case(spec, opts) |> Map.put(:trial, trial)

        IO.puts(
          "  #{result.succeeded}/#{result.completed} successful, #{Float.round(result.successful_per_second, 1)} successful RPC/s, checks=#{result.checks.passed}"
        )

        # Persist each trial so partial results survive later failures.
        File.write!(Path.join(output, "#{trial}-#{spec.name}.json"), JSON.encode!(result))
        result
      end

    report = %{
      metadata: %{
        utc: DateTime.to_iso8601(DateTime.utc_now()),
        elixir: System.version(),
        otp: otp_version(),
        cpu: cpu(),
        erts: to_string(:erlang.system_info(:version)),
        architecture: to_string(:erlang.system_info(:system_architecture)),
        schedulers: :erlang.system_info(:schedulers_online),
        git_head: git_head(),
        dirty_worktree: dirty_worktree?(),
        options: Map.new(opts)
      },
      results: results
    }

    File.write!(Path.join(output, "results.json"), JSON.encode!(report))
    File.write!(Path.join(output, "summary.md"), summary(report))
    IO.puts("Results: #{output}/summary.md")

    unless Enum.all?(results, & &1.checks.passed),
      do: raise("load benchmark correctness checks failed")

    :ok
  end

  @doc "Starts `count` clients with cached synthetic keys, connected to `server`."
  @spec start_accounts(map(), pos_integer(), pos_integer()) :: [map()]
  def start_accounts(server, count, limit) do
    for _index <- 1..count do
      saved = %Telixir.Storage.Data{
        dc: 2,
        test: true,
        addresses: %{2 => {{127, 0, 0, 1}, server.port}},
        auth_keys: %{2 => server.auth}
      }

      {:ok, storage} = Agent.start_link(fn -> %{data: saved, peers: %{}} end)
      name = {:load_benchmark, make_ref()}

      {:ok, account} =
        Telixir.start_link(
          name: name,
          api_id: 1,
          api_hash: "synthetic-benchmark",
          test: true,
          max_pending: limit,
          storage: {Telixir.Storage.Memory, agent: storage}
        )

      # Telixir.start_link/1 returns the account supervisor; measurements below (state, memory,
      # reductions) are about the client process itself, its first child.
      {:ok, client, _entry} = Telixir.Client.Lookup.lookup(name)
      {:ok, entry} = Telixir.Client.Client.session(client, 5000)
      %{account: account, client: client, session: entry.session, storage: storage}
    end
  end

  defp load(accounts, spec, server, sequence, opts) do
    clients = accounts |> Enum.map(& &1.client) |> List.to_tuple()
    timeout = if spec.mode == :silent, do: 100, else: 5000

    call =
      case spec.request do
        :app_config -> &invoke(&1, sequence, server.payload, timeout)
        :upload -> &invoke_upload(&1, sequence, server.part, timeout)
      end

    tasks =
      for index <- 0..(spec.workers - 1) do
        client = elem(clients, rem(index, spec.accounts))

        Task.async(fn ->
          receive do
            {:go, deadline} -> worker(client, call, deadline, Metrics.new())
          end
        end)
      end

    start = now_us()
    deadline = start + Keyword.get(opts, :duration_ms, 2000) * 1000
    Enum.each(tasks, &send(&1.pid, {:go, deadline}))

    stats =
      Enum.reduce(tasks, Metrics.new(), fn task, acc ->
        Metrics.merge(acc, Task.await(task, :infinity))
      end)

    {stats, (now_us() - start) / 1_000_000}
  end

  defp worker(client, call, deadline, stats) do
    if now_us() < deadline do
      start = now_us()
      status = call.(client)
      next = Metrics.record(stats, status, now_us() - start)
      # Avoid a rejection spin loop dominating the VM in the overload scenario.
      if status == :overloaded, do: Process.sleep(1)
      worker(client, call, deadline, next)
    else
      stats
    end
  end

  @doc """
  One checked `upload.saveFilePart` call: `:ok` when the server confirms it received `part`
  intact, an error type, or `:bad_reply`.
  """
  @spec invoke_upload(term(), :atomics.atomics_ref(), binary(), timeout()) :: atom()
  def invoke_upload(client, sequence, part, timeout) do
    number = rem(:atomics.add_get(sequence, 1, 1), 2_147_483_647)
    request = %{_: :"upload.saveFilePart", file_id: 1, file_part: number, bytes: part}

    case Telixir.invoke(client, request, timeout: timeout) do
      {:ok, true} -> :ok
      {:error, %Telixir.Error{type: type}} -> type
      _unexpected -> :bad_reply
    end
  end

  @doc "One checked `help.getAppConfig` call: `:ok`, an error type, or `:bad_reply`."
  @spec invoke(term(), :atomics.atomics_ref(), binary(), timeout()) :: atom()
  def invoke(client, sequence, payload, timeout) do
    hash = :atomics.add_get(sequence, 1, 1)

    case Telixir.invoke(client, %{_: :"help.getAppConfig", hash: hash}, timeout: timeout) do
      {:ok, %{_: :"help.appConfig", hash: ^hash, config: %{_: :jsonString, value: ^payload}}} ->
        :ok

      {:error, %Telixir.Error{type: type}} ->
        type

      _unexpected ->
        :bad_reply
    end
  end

  @doc "Waits up to `remaining_ms` for request, caller, waiting and ACK queues to empty."
  @spec drain([map()], integer()) :: map()
  def drain(accounts, remaining_ms) do
    counts =
      Enum.reduce(accounts, %{pending: 0, queued: 0, callers: 0, waiting: 0, acks: 0}, fn a,
                                                                                          acc ->
        {_state, data} = :sys.get_state(a.session, 1000)
        client = :sys.get_state(a.client, 1000)

        %{
          pending: acc.pending + map_size(data.pending),
          queued: acc.queued + map_size(data.queued),
          callers: acc.callers + map_size(data.callers),
          waiting: acc.waiting + map_size(client.waiting),
          acks: acc.acks + data.ack_count
        }
      end)

    if Enum.all?(Map.values(counts), &(&1 == 0)) or remaining_ms <= 0 do
      counts
    else
      Process.sleep(10)
      drain(accounts, remaining_ms - 10)
    end
  end

  defp checks(spec, stats, drained, final, recovered, server) do
    healthy_ok = spec.mode != :healthy or (stats.success == stats.count and stats.count > 0)

    silent_ok =
      spec.mode != :silent or (stats.success == 0 and Map.get(stats.errors, :timeout, 0) > 0)

    overloaded_ok = spec.name != "overload" or Map.get(stats.errors, :overloaded, 0) > 0

    reconnect_ok =
      spec.mode != :reconnect or
        (server.forced_disconnects == spec.accounts and stats.success > 0)

    queues_empty = Enum.all?(Map.values(drained) ++ Map.values(final), &(&1 == 0))
    known_errors = Enum.all?(Map.keys(stats.errors), &(&1 in [:timeout, :overloaded]))

    %{
      passed:
        healthy_ok and silent_ok and overloaded_ok and reconnect_ok and queues_empty and recovered and
          known_errors,
      healthy_ok: healthy_ok,
      silent_ok: silent_ok,
      overloaded_ok: overloaded_ok,
      reconnect_ok: reconnect_ok,
      queues_empty: queues_empty,
      recovered: recovered,
      known_errors: known_errors
    }
  end

  @doc "Garbage-collects live client-side processes (outside any timed load)."
  @spec collect([pid()]) :: :ok
  def collect(pids) do
    # This is outside timed load. Compare live client processes after explicit GC.
    Enum.each(pids, fn pid -> if Process.alive?(pid), do: :erlang.garbage_collect(pid) end)
  end

  defp stop(pid, function), do: if(Process.alive?(pid), do: function.(pid))
  defp now_us, do: System.monotonic_time(:microsecond)

  defp git_head do
    case System.cmd("git", ["rev-parse", "HEAD"]) do
      {head, 0} -> String.trim(head)
      _error -> "unknown"
    end
  end

  defp otp_version do
    root = to_string(:code.root_dir())
    release = to_string(:erlang.system_info(:otp_release))

    case File.read(Path.join([root, "releases", release, "OTP_VERSION"])) do
      {:ok, version} -> String.trim(version)
      _missing -> release
    end
  end

  defp cpu do
    case :os.type() do
      {:unix, :darwin} ->
        case System.cmd("sysctl", ["-n", "machdep.cpu.brand_string"]) do
          {name, 0} -> String.trim(name)
          _missing -> "unknown"
        end

      {:win32, _name} ->
        System.get_env("PROCESSOR_IDENTIFIER", "unknown")

      _other ->
        "unknown"
    end
  end

  defp dirty_worktree? do
    case System.cmd("git", ["status", "--porcelain"]) do
      {status, 0} -> String.trim(status) != ""
      _error -> true
    end
  end

  defp summary(report) do
    rows =
      for r <- report.results do
        p = r.successful_latency_ms
        m = r.memory

        "| #{r.trial} | #{r.scenario} | #{r.accounts}/#{r.workers} | #{Float.round(r.successful_per_second, 1)} | #{r.succeeded}/#{r.completed} | #{Map.get(r.errors, :timeout, 0)}/#{Map.get(r.errors, :overloaded, 0)} | #{p.p50 || "—"}/#{p.p95 || "—"}/#{p.p99 || "—"}/#{p.max || "—"} | #{Float.round(m.sampled.peak.client_process_bytes / 1024, 1)} | #{Float.round(m.after_recovery_and_gc.client_process_bytes / 1024, 1)} | #{r.checks.passed} |"
      end

    """
    # Local encrypted RPC load benchmark

    UTC: #{report.metadata.utc}. Elixir #{report.metadata.elixir}, OTP #{report.metadata.otp}, #{report.metadata.architecture}.
    #{report.metadata.cpu}, #{report.metadata.schedulers} schedulers. Synthetic 1-node client + server; no real Telegram traffic. Cached keys exclude login/DH. Working tree dirty=#{report.metadata.dirty_worktree}, based on #{report.metadata.git_head}.

    | Trial | Scenario | Accounts/callers | Successful RPC/s | Success/completed | Timeout/overload | Success p50/p95/p99/max ms | Sampled client peak KiB | Recovered client KiB after GC | Checks |
    |---|---|---|---:|---|---|---|---:|---:|---|
    #{Enum.join(rows, "\n")}

    RPC/s uses actual elapsed load time, including completion of calls started before the duration ended. Closed-loop callers wait for each result, so this does not measure open-loop overload or avoid coordinated omission. Rejections have a 1 ms backoff outside the latency timer. Histograms report rounded-up nearest-rank percentile bounds (1 µs bins below 100 µs, then 10/100/1000/10000/100000 µs bins). Detailed JSON separates success and all-call latency, errors, server counts, post-load queues, recovery probe duration, sampled client/session/VM memory and VM GC counters.

    Peak memory is sampled, not an exact high-water mark. Client memory sums the client, session and storage process heaps; shared off-heap binaries are not included there. VM binary/total memory includes the fake server, caller tasks, collector, runtime and earlier result records. It is not per-account retained memory. Post-recovery memory is taken after draining requests and explicitly garbage-collecting live client processes. The server decodes and encrypts every RPC on the same VM and may limit throughput. See bench/README.md for commands and scope.
    """
  end
end
