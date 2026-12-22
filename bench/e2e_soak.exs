# Repeated timeout / reconnect / recovery cycles on the same accounts, to check whether
# memory or resources are retained across cycles (the e2e benchmark uses fresh accounts).
#
#     mix run bench/e2e_soak.exs [--cycles 20] [--accounts 16] [--workers 32]
#                                [--healthy-ms 2000] [--silent-ms 1000] [--reconnect-ms 1500]
#                                [--server-error-ms 1000] [--no-reconnect] [--payload-bytes 1024] [--output dir]
#
# Exits unsuccessfully if a phase misbehaves, queues don't drain, or a count that must stay
# constant (processes, ports, session monitors, connections, registry entries) changes.
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)
Code.require_file("support/load_soak.exs", __DIR__)

{opts, [], []} =
  OptionParser.parse(System.argv(),
    strict: [
      cycles: :integer,
      accounts: :integer,
      workers: :integer,
      healthy_ms: :integer,
      silent_ms: :integer,
      reconnect_ms: :integer,
      server_error_ms: :integer,
      reconnect: :boolean,
      payload_bytes: :integer,
      output: :string
    ]
  )

defaults = [
  cycles: 20,
  accounts: 16,
  workers: 32,
  healthy_ms: 2000,
  silent_ms: 1000,
  reconnect_ms: 1500,
  reconnect: true,
  server_error_ms: 0,
  payload_bytes: 1024
]

opts = Keyword.merge(defaults, opts)

for key <- [:cycles, :accounts, :workers, :healthy_ms, :silent_ms, :reconnect_ms] do
  unless opts[key] > 0, do: raise(ArgumentError, "#{key} must be positive")
end

unless opts[:server_error_ms] >= 0 and opts[:payload_bytes] >= 0,
  do: raise(ArgumentError, "server_error_ms and payload_bytes must be non-negative")

stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
output = Keyword.get(opts, :output, "bench/results/e2e_soak/#{stamp}")
File.mkdir_p!(output)

on_cycle = fn result ->
  s = result.snapshot

  IO.puts(
    "cycle #{result.cycle}: checks=#{Enum.all?(Map.values(result.checks))} " <>
      "client=#{Float.round(s.client_process_bytes / 1024, 1)}KiB binary=#{Float.round(s.vm_binary_bytes / 1024, 1)}KiB " <>
      "total=#{Float.round(s.vm_total_bytes / 1_048_576, 2)}MiB processes=#{s.process_count} ports=#{s.port_count} monitors=#{s.session_monitors}"
  )

  File.write!(Path.join(output, "cycle-#{result.cycle}.json"), JSON.encode!(result))
end

report = Bench.LoadSoak.run(Keyword.put(opts, :on_cycle, on_cycle))

metadata = %{
  utc: DateTime.to_iso8601(DateTime.utc_now()),
  git_head: System.cmd("git", ["rev-parse", "HEAD"]) |> elem(0) |> String.trim(),
  architecture: to_string(:erlang.system_info(:system_architecture)),
  dirty_worktree: System.cmd("git", ["status", "--porcelain"]) |> elem(0) |> String.trim() != "",
  source_sha256:
    Map.new(
      [
        "bench/e2e_soak.exs",
        "bench/support/load_soak.exs",
        "bench/support/load_server.exs",
        "bench/support/load_runner.exs",
        "mix.lock"
      ],
      fn path ->
        {path, :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)}
      end
    ),
  elixir: System.version(),
  otp: to_string(:erlang.system_info(:otp_release)),
  schedulers: :erlang.system_info(:schedulers_online),
  options: opts |> Keyword.delete(:on_cycle) |> Map.new()
}

File.write!(Path.join(output, "soak.json"), JSON.encode!(Map.put(report, :metadata, metadata)))
IO.puts(JSON.encode!(report.analysis))
IO.puts("Results: #{output}/soak.json")
unless report.analysis.passed, do: raise("soak checks failed")
