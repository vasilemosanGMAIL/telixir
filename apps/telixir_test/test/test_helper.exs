# The fake Telegram of telixir's tests (and mtproto's fake servers under it), a scripted
# bot, and an account logged in through a real session file: telixir_test runs against them.
mtproto_support = Path.expand("../../telixir_mtproto/test/support", __DIR__)
telixir_support = Path.expand("../../telixir/test/support", __DIR__)
Code.require_file("fake_server.exs", mtproto_support)
Code.require_file("fake_dc.exs", mtproto_support)
Code.require_file("tl_defaults.exs", telixir_support)
Code.require_file("fake_telegram.exs", telixir_support)
Code.require_file("fake_media.exs", telixir_support)
Code.require_file("fake_files.exs", telixir_support)
Code.require_file("fake_history.exs", telixir_support)
Code.require_file("fake_actions.exs", telixir_support)
Code.require_file("support/suite.exs", __DIR__)

Telixir.MTProto.FakeServer.rsa()
:ok = Telixir.Test.Suite.start()

# Telixir.Test.Case tags its tests :telegram_e2e; here they run against the fake, so nothing is
# excluded.
# assert_receive waits up to 2 s, not 100 ms: under the whole suite's load a message that comes
# "at once" can take longer. refute_receive keeps 100 ms.
ExUnit.start(exclude: [], capture_log: true, assert_receive_timeout: 2_000)
ExUnit.after_suite(fn _result -> File.rm_rf!(Telixir.Test.Suite.get(:dir)) end)
