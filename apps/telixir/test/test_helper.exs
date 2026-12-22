# Fake servers shared with the mtproto app's tests, and this app's fake Telegram.
mtproto_support = Path.expand("../../telixir_mtproto/test/support", __DIR__)
Code.require_file("fake_server.exs", mtproto_support)
Code.require_file("fake_dc.exs", mtproto_support)
Code.require_file("fake_proxy.exs", mtproto_support)
Code.require_file("support/tl_defaults.exs", __DIR__)
Code.require_file("support/fake_telegram.exs", __DIR__)
Code.require_file("support/fake_media.exs", __DIR__)
Code.require_file("support/fake_files.exs", __DIR__)
Code.require_file("support/fake_history.exs", __DIR__)
Code.require_file("support/fake_actions.exs", __DIR__)
Code.require_file("support/fake_members.exs", __DIR__)
Code.require_file("support/telemetry_capture.exs", __DIR__)

# Generate the fake server's RSA key pair once, before async tests could race to make two.
Telixir.MTProto.FakeServer.rsa()

# E2E tests hit Telegram test DCs; run them with `mix test.e2e`.
# A message that comes "at once" can take longer than ExUnit's 100 ms default under the whole
# suite's load (48 tests at a time): assert_receive waits up to 5 s. refute_receive keeps 100 ms.
ExUnit.start(exclude: [:telegram_e2e], capture_log: true, assert_receive_timeout: 5_000)
