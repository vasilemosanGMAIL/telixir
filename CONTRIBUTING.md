# Contributing

Bug reports, documentation fixes and code are welcome. For a larger change, open an issue first, so
we can agree on the shape before you write it. Security problems go to [SECURITY.md](SECURITY.md),
never to a public issue.

## Set up

You need the versions in `.tool-versions` (Elixir 1.20 on OTP 29; `asdf install` or `mise install`
gets them). The library itself supports Elixir 1.18 on OTP 27 and later, and CI runs the tests there
too, so don't use newer features in `apps/`. One that's easy to miss: `size(^var)` in a binary pattern
needs Elixir 1.20, and `size(var)` warns there; use `:erlang.split_binary/2`. So does a call to your own
function inside `size(...)`.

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
match. First check the packages, as CI does:

```sh
tools/packages.sh check
```

It builds the four tarballs with the `mix.exs` files that are published, installs them in a new project
from a local copy of hex.pm, has a bot conversation there, and rehearses the publishing. It publishes
nothing.
`tools/packages.sh build DIR` only builds them, to look at their files and dependencies.

Put the date in the changelog, commit, and check the docs and the version for the tag you're about to
make:

```sh
elixir tools/release_check.exs v0.3.1
```

Tag that commit, push the tag, and check it out: the source links in the docs point to it.

Sign in once with `mix hex.user auth`. The packages depend on each other, so publish them in this
order, and stop at the first that fails:

```sh
tools/packages.sh publish telixir_tl
tools/packages.sh publish telixir_mtproto
tools/packages.sh publish telixir
tools/packages.sh publish telixir_test
```

Each command publishes a package, once you confirm, and then its docs. It works in a temporary copy,
where the other packages come from Hex instead of this repository. If only the docs fail, run
`mix hex.publish docs` in the app's folder.

The first release of a package can be replaced or taken back for 24 hours, a later one for an hour:
`mix hex.publish --revert VERSION`. After that, `mix hex.retire` only warns people off it.

## License

By contributing, you agree that your work is licensed under the [Apache License 2.0](LICENSE), as its
section 5 says.
