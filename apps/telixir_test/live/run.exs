# The live suite: Telixir.Test against real Telegram, with your own account, in your Saved
# Messages,
# with Telegram's @BotFather (read-only commands; a reaction set, then taken off), reading
# large public channels and your chat list (nothing sent there, nothing joined). It marks
# Saved Messages and @BotFather as read. Run it yourself, never in CI:
#
#     $env:TG_API_ID = "..."; $env:TG_API_HASH = "..."; $env:TG_SESSION_KEY = "..."  # PowerShell
#     mix telixir.login live      # once: the session stays in ~/.tg_test/live.session
#     mix test.live               # this file
#
# TG_SESSION_KEY isn't from Telegram: it's a key you create once, 32 random bytes in base64
# that encrypt the session file (see Telixir.Test.Account for the command).
# The account is `live` in config/config.exs. Messages go to your Saved Messages and to
# @BotFather only, and each test deletes its own afterwards. Public channels are only read
# (one @telegram post is forwarded into your Saved Messages, then deleted there).
# A failure prints that test's conversation.
live = __DIR__
Code.require_file("png.exs", live)

ExUnit.start(autorun: false, exclude: [], capture_log: true, timeout: 600_000, trace: true)

for file <- Path.wildcard(Path.join(live, "*_test.exs")), do: Code.require_file(file)

%{failures: failures} = ExUnit.run()
if failures > 0, do: System.halt(1)
