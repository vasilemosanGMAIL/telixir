# Local Telixir.invoke -> encrypted MTProto -> TCP -> fake Telegram -> caller decode.
# Run: mix run bench/e2e_load.exs --duration-ms 2000 --trials 3
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)
Bench.LoadRunner.main(System.argv())
