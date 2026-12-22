# Contributing

Bug reports, documentation fixes and code are welcome. For a larger change, open an issue first, so
we can agree on the shape before you write it. Security problems go to [SECURITY.md](SECURITY.md),
never to a public issue.

## Set up

You need the versions in `.tool-versions` (Elixir 1.20 on OTP 29; `asdf install` or `mise install`
gets them).

```sh
mix deps.get
git config core.hooksPath .githooks   # runs every check before a commit
mix test
```

The tests need no Telegram account and no network.

| App | What it holds |
|---|---|
| `apps/telixir_tl` | The TL schema and its compile-time codec |
| `apps/telixir_mtproto` | Crypto, transports and the encrypted session |
| `apps/telixir` | Accounts, login, updates and the `Telixir` API |
| `apps/telixir_test` | Offline and live tests of bots, from ExUnit |

## Before you open a pull request

- **`mix precommit` passes.** It runs what CI runs: compiler warnings as errors, formatting, Credo,
  Sobelow, dependency audits, documentation, tests with at least 90% coverage per app, and Dialyzer.
  The first run builds the Dialyzer tables and takes several minutes.
- **A test covers the change.** A bug fix comes with a test that failed before it.
- **Public functions have `@doc` and `@spec`**, and errors are `{:error, %Telixir.Error{}}`.
- **The changelog has a line** if users will notice the change, under **Breaking** if they have to
  do something.
- **Code on a hot path comes with a benchmark**, before and after; see [bench/README.md](https://github.com/vasilemosanGMAIL/telixir/blob/main/bench/README.md).

## Two rules that don't bend

- **No NIFs**, ours or in a runtime dependency, and no new runtime dependency without a strong
  reason.
- **Code is written from Telegram's documentation**, not translated from other clients. Pyrogram in
  particular is under the LGPL. If you looked at another project to understand something, say so in
  the pull request.

[CLAUDE.md](https://github.com/vasilemosanGMAIL/telixir/blob/main/CLAUDE.md) has the full project rules. It's written for coding assistants, and
applies to everyone. You may use such tools, but you answer for what you submit.

## Test data

Never commit or paste a real session file, auth key, API hash, bot token, phone number or
conversation. Use invented data.

Two suites talk to the real Telegram. Run them yourself, with an account you can afford to lose,
and never in CI:

```sh
mix telixir.login live   # once
mix test.live
```

They need `TG_API_ID`, `TG_API_HASH` and `TG_SESSION_KEY`; see `Telixir.Test.Account`. The login flow has its
own check, `mix run apps/telixir/scripts/live_login.exs`.

## Releasing

For maintainers. The version is in the root `mix.exs` and in each app's `mix.exs`, and all five must
match. The packages depend on each other, so they are published in this order, each from its own
folder: `telixir_tl`, `telixir_mtproto`, `telixir`, `telixir_test`.

```sh
cd apps/telixir_tl
TELIXIR_PUBLISH=1 mix hex.build            # look at the files, the version and the dependencies
TELIXIR_PUBLISH=1 mix hex.publish package
mix hex.publish docs
```

`TELIXIR_PUBLISH=1` turns the umbrella dependencies into versioned ones, which Hex requires.

## License

By contributing, you agree that your work is licensed under the [Apache License 2.0](LICENSE), as its
section 5 says.
