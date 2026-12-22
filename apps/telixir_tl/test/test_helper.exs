Code.require_file("support/tl_generators.exs", __DIR__)

# E2E tests hit Telegram test DCs; run them with `mix test.e2e`.
# A message that comes "at once" can take longer than ExUnit's 100 ms default under the whole
# suite's load (48 tests at a time): assert_receive waits up to 2 s. refute_receive keeps 100 ms.
ExUnit.start(exclude: [:telegram_e2e], capture_log: true, assert_receive_timeout: 2_000)
