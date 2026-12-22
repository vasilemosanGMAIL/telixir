# Profiles the e2e load harness (msacc, reductions by process kind, per-RPC cost, tprof).
# Not a throughput benchmark: profilers slow the VM. Run separately from timed runs:
#
#     mix run bench/e2e_profile.exs [--accounts 16] [--workers 64] [--duration-ms 5000]
#                                   [--payload-bytes 1024] [--output path.json]
Mix.ensure_application!(:runtime_tools)
Mix.ensure_application!(:tools)
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)
Code.require_file("support/load_profile.exs", __DIR__)

{opts, [], []} =
  OptionParser.parse(System.argv(),
    strict: [
      accounts: :integer,
      workers: :integer,
      duration_ms: :integer,
      payload_bytes: :integer,
      tprof_ms: :integer,
      output: :string
    ]
  )

opts = Keyword.merge([accounts: 16, workers: 64, duration_ms: 5000, payload_bytes: 1024], opts)
report = Bench.LoadProfile.run(opts)
json = JSON.encode!(report)

case opts[:output] do
  nil -> :ok
  path -> File.mkdir_p!(Path.dirname(path)) && File.write!(path, json)
end

IO.puts(json)
