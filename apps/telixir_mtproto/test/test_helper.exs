Code.require_file("support/fake_server.exs", __DIR__)
Code.require_file("support/fake_dc.exs", __DIR__)
Code.require_file("support/vectors.exs", __DIR__)
Code.require_file("support/fake_proxy.exs", __DIR__)

# Generate the fake server's RSA key pair once, before async tests could race to make two.
Telixir.MTProto.FakeServer.rsa()

# E2E tests hit Telegram test DCs; run them with `mix test.e2e`.
# A message that comes "at once" can take longer than ExUnit's 100 ms default under the whole
# suite's load (48 tests at a time): assert_receive waits up to 2 s. refute_receive keeps 100 ms.
ExUnit.start(exclude: [:telegram_e2e], capture_log: true, assert_receive_timeout: 2_000)
