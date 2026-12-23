# Telixir

A Telegram client for Elixir, for **user accounts and bots**. It speaks Telegram's own protocol,
MTProto 2.0, directly: no Python or Node process next to your app, no Bot API server, and no
NIFs. Each account is a supervised process, so one node can run many.

```elixir
{:ok, message} = Telixir.send_message(:agent_42, "@ana", "Lunch at 13:00?")
{:ok, _reply} = Telixir.reply(message, "Same place", silent: true)
```

> Telixir is an independent project. It isn't affiliated with, endorsed by or supported by
> Telegram.

## Status

**Version 0.3 is an early release.** The API can still change between minor versions, and every
such change is in the [changelog](CHANGELOG.md).

What it does:

- login by QR code, by login code with 2FA, or by bot token, with encrypted sessions that survive
  restarts;
- messages, files, albums, formatting, buttons, reactions, history, groups and members;
- handlers that receive each chat's updates in order, and catch up after a disconnect;
- raw calls to any method of Telegram's API (layer 232), checked before they're sent;
- SOCKS5 and MTProxy connections, and `:telemetry` events;
- a fake Telegram, for testing bots in CI.

Telixir doesn't implement all of MTProto. Temporary keys (perfect forward secrecy), WebSocket and HTTP
transports, secret chats and calls are missing, and some parts were tested only against a fake server:
CDN downloads, proxies, and runs of many hours. [What is supported](guides/protocol-support.md) has the
whole list.

## Requirements

Elixir 1.18 or later, on OTP 27 or later. The only runtime dependency outside Elixir and OTP is
`:telemetry`, so nothing is compiled from C.

## Installation

Add it to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:telixir, "~> 0.3.0"},
    # Optional: test your bots offline.
    {:telixir_test, "~> 0.3.0", only: :test}
  ]
end
```

`~> 0.3.0` takes bug fixes, not 0.4, which may change the API.

Telixir is four packages, but most projects add only `telixir`:

| Package | What it does | Do you add it? |
|---|---|---|
| [`telixir`](https://hexdocs.pm/telixir) | The client: accounts, login, messages, bots | Yes |
| [`telixir_test`](https://hexdocs.pm/telixir_test) | Tests for your bots, offline or live | Only for tests |
| [`telixir_mtproto`](https://hexdocs.pm/telixir_mtproto) | The encrypted connection to Telegram | No, it comes with `telixir` |
| [`telixir_tl`](https://hexdocs.pm/telixir_tl) | Telegram's binary format | No, it comes with `telixir` |

## Quick start

You need an `api_id` and an `api_hash`, for bots too. Create them at
[my.telegram.org](https://my.telegram.org), under "API development tools". You also need a key that
encrypts the session file. Make it once, and keep it with your other secrets:

```sh
openssl rand -base64 32
```

Then add the client to your supervision tree. Its `:name` is how you refer to it everywhere:

```elixir
children = [
  {Telixir,
   name: :agent_42,
   api_id: String.to_integer(System.fetch_env!("TG_API_ID")),
   api_hash: System.fetch_env!("TG_API_HASH"),
   storage:
     {Telixir.Storage.File,
      path: "agent_42.session", key: Base.decode64!(System.fetch_env!("TG_SESSION_KEY"))}}
]
```

### With your own account

Log in once, from `iex -S mix`. Telegram often doesn't deliver login codes to third-party apps, so
a QR code is the reliable way. With `{:eqrcode, "~> 0.3.0"}` in your dependencies:

```elixir
Telixir.qr_login(:agent_42, qr: fn code -> code.url |> EQRCode.encode() |> EQRCode.render() end)
```

Scan it in your Telegram app, under Settings → Devices → Link Desktop Device. The session is saved,
so the next start is already logged in:

```elixir
{:ok, me} = Telixir.me(:agent_42)
{:ok, _message} = Telixir.send_message(:agent_42, "me", "Hello from Elixir")
```

An account with 2FA needs `password:` too; see [Accounts and storage](guides/accounts-and-storage.md).

### With a bot

Get a token from [@BotFather](https://t.me/BotFather), write a handler, and start both. The bot logs
in by itself:

```elixir
defmodule MyApp.EchoBot do
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "/start" <> _rest} = msg, _state),
    do: Telixir.reply(msg, "Send me something")

  def handle_message(msg, _state), do: Telixir.reply(msg, "You said: #{msg.text}")
end

children = [
  {Telixir,
   name: :echo_bot,
   api_id: api_id,
   api_hash: api_hash,
   bot_token: System.fetch_env!("BOT_TOKEN"),
   storage: {Telixir.Storage.File, path: "echo_bot.session", key: session_key}},
  {MyApp.EchoBot, client: :echo_bot}
]
```

## Guides

- [Accounts and storage](guides/accounts-and-storage.md): login, many accounts, proxies, and
  where sessions live
- [Messages, files and history](guides/messages.md)
- [Bots](guides/bots.md) and [multi-step dialogs](guides/dialogs.md)
- [Phoenix](guides/phoenix.md): supervision, configuration and login from a LiveView
- [Testing](guides/testing.md): offline and live
- [What is supported](guides/protocol-support.md), and how it was checked
- [Coming from Telethon, Pyrogram or mtcute](guides/migrating.md)
- [Upgrading](guides/upgrading.md)

## Keep sessions secret

**A session file is a login.** Whoever has the file and its key can use the account as you do,
without a password or a code.

- The session file and the `.peers` file next to it are encrypted (AES-256-GCM). Keep the key
  somewhere else, never beside the files or in the repository.
- Add `*.session` and `*.session.peers` to `.gitignore`.
- If a session leaks, end it at once in Telegram, under Settings → Devices.
- Telixir doesn't log auth keys, tokens, passwords or phone numbers, and hides them from
  `inspect/1`.

Found a security problem? Please report it privately: [SECURITY.md](SECURITY.md).

## Use it responsibly

You use Telegram's API with your own `api_id`, under
[Telegram's API terms](https://core.telegram.org/api/terms) and
[terms of service](https://telegram.org/tos). Read them before you build on this.

- Don't send spam, add people to groups without asking, or collect people's data without a legal
  basis. Telegram limits and bans accounts for it, and may ban the `api_id`.
- Automating a **user account** is riskier than running a bot. If a bot can do the job, use one.
- Respect `FLOOD_WAIT`. Telixir sleeps through short waits and returns long ones to you as errors.
- Try things out with an account you can afford to lose.

## Performance

On an M1 Pro, 16 accounts made about 80,000 encrypted requests a second against a fake server on
the same machine, and an idle account takes about 17 KB of memory. Telegram's own limits are far
lower. [The results](bench/RESULTS.md) list the machines, the method, a comparison with Telethon and
mtcute, and the limits of these numbers.

On Windows, start the VM with `+MBmmbcs 1024`; the [Phoenix guide](guides/phoenix.md) says why.

## Roadmap

Before 1.0:

- live checks of what was only [tested offline](guides/protocol-support.md);
- history, chat lists and downloads in `Telixir.Test.Fake`;
- pacing requests ahead of Telegram's limits, not only waiting after a `FLOOD_WAIT`.

Later, if people need them: temporary keys, and helpers for more of the API. Anything without
a helper already works through `Telixir.invoke/3`.

## Contributing

The repository is an umbrella of four packages: `telixir_tl` (the schema and its codec),
`telixir_mtproto` (crypto, transports and the session), `telixir` (the client) and `telixir_test`.
[CONTRIBUTING.md](CONTRIBUTING.md) explains how to set it up and what a change needs.

## License

Copyright 2026 Vasile Moșan. Telixir is licensed under the [Apache License 2.0](LICENSE).

- The TL schemas in `apps/telixir_tl/schema/` come from [TDLib](https://github.com/tdlib/td)
  and keep their own license, the Boost Software License 1.0.
- The test vectors in `apps/*/test/fixtures/` were generated by running
  [Telethon](https://github.com/LonamiWebs/Telethon) and
  [mtcute](https://github.com/mtcute/mtcute), both under the MIT license. Neither is a
  dependency, and the packages don't contain the vectors.
