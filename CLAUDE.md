# Elixir Telegram client: native MTProto

A pure Elixir/Erlang implementation of Telegram's MTProto 2.0 protocol, with a full user-account and bot client on top.
Inspired by mtcute (TypeScript), Telethon and Pyrogram (Python). Code is written from the spec, never translated
line by line from those projects (Pyrogram is LGPL/GPL).

Developed on Elixir 1.20 / OTP 29 (OpenSSL 3.5). Supported from Elixir 1.18 / OTP 27: code in `apps/` must
compile without warnings and pass its tests there too (CI job `compatibility`).

## Two layers, two rule sets

| Layer | Where | Priority | Guidance |
|---|---|---|---|
| **Core** | `apps/telixir_tl`, `apps/telixir_mtproto`, internals of `apps/telixir` (sessions, updates engine, storage, file transfer) | **Performance first**: least overhead, efficient data structures, benchmarked | Skill `core-performance` |
| **Public API** | `Telixir` facade, high-level methods, dispatcher, `telixir_test` | **Ease of use**: better than mtcute / Telethon / Pyrogram | Skill `api-design` |

Load the matching skill before writing or reviewing code in that layer. When a change touches both, the core
rules win inside the core and the API never leaks core internals.

## Non-negotiable rules (both layers)

- **No NIFs**: none of our own, and no runtime dependency that ships one (check transitive deps). OTP's
  own built-in NIF modules (`:crypto`, `:zlib`, `:erlang`) are allowed. Dev/test-only tooling
  (`runtime: false`) is exempt because it never ships.
- **Dependencies are justified**: pure Elixir/Erlang only. A core dependency needs a written reason in the PR/commit
  (what it does that the standard library can't, and a benchmark if it's on a hot path). Prefer a small in-house module
  over a large dependency.
- **Clean code**: every quality gate below passes, `@spec` on every public function, `@moduledoc`/`@doc` on
  everything public, small functions with pattern-matched heads.
- **Secrets**: auth keys, session files, API hash, 2FA passwords, and phone numbers are secrets. Never log them, never
  commit them, and derive `Inspect` with those fields excluded. Tests use Telegram test DCs and fake data only.
- **Errors**: return `{:ok, value} | {:error, %Telixir.Error{}}`. Raise only in `!` variants, for programmer errors, or at
  compile time.

## Layout (umbrella)

```
apps/
  telixir_tl/          TL schema parser + compile-time codegen, binary encode/decode
  telixir_mtproto/     crypto (AES-IGE on :crypto ECB, SHA, RSA, PQ, DH, SRP), transports, session :gen_statem
  telixir/   per-account supervision tree, DC router, auth flow, updates engine, storage, files, high-level API
  telixir_test/     ExUnit helpers for E2E tests on Telegram test DCs
bench/         Benchee scripts; a summary of the results is in bench/RESULTS.md
```

## Quality gates (warnings are errors)

`mix precommit` runs automatically from the git hook `.githooks/pre-commit` (enable once per clone with
`git config core.hooksPath .githooks`; never bypass it with `--no-verify`). [CI](.github/workflows/ci.yml) runs its
three parts (`mix ci.static`, `mix ci.test`, `mix ci.dialyzer`) as parallel jobs, installs the Hex packages in a new
project (`tools/packages.sh check`), runs the offline tests on the oldest supported versions and on Windows, and scans
the history for secrets. Tool versions are pinned in `.tool-versions` (asdf/mise).

| Gate | Policy |
|---|---|
| `compile --warnings-as-errors --all-warnings` | Fails on any warning, including from cached modules (Elixir 1.20 type warnings too) |
| `format --check-formatted` | Formatter is the style authority |
| `deps.unlock --check-unused` | No stale lock entries |
| `xref graph --label compile-connected --fail-above 0` | No compile-time coupling between modules |
| `xref graph --format cycles --fail-above 0` | No dependency cycles between files (keeps `telixir_tl` → `telixir_mtproto` → `telixir` layered) |
| `credo --strict` | `.credo.exs`: strict mode, **every opt-in check enabled** (incl. `Specs`, `StrictModuleLayout`, `NestedFunctionCalls`, `ModuleDependencies`, `ABCSize`, `UnsafeToAtom`). Only 3 off, with reasons in the file. Line limit 98 (matches the formatter). Unused variables use meaningful names (`_args`) |
| `cmd mix sobelow --private --skip --exit low` | Per app (Sobelow can't scan an umbrella root, and `--root` crashes on Windows paths); fails on any finding, even low confidence. `--skip` honours a `# sobelow_skip ["Check"]` comment above a function, which needs a reason like a Credo disable |
| `mix hex.audit` (subprocess) | No retired packages |
| `deps.audit` (mix_audit) | No known vulnerable dependencies |
| `docs --warnings-as-errors` | ExDoc builds cleanly (broken references fail) |
| `test --warnings-as-errors --cover` | `precommit` only. Each app needs ≥ 90% line coverage (`test_coverage` in its `mix.exs`); only `Telixir.Client.Application` is excluded, since it starts before coverage tracking |
| `dialyzer` | Flags `:error_handling :extra_return :missing_return :unmatched_returns :underspecs :unknown`; PLTs in `priv/plts` (git-ignored, cache in CI). No ignore file: fix the code or the spec |

Never weaken a gate to get green. If a check is truly wrong for a case, disable it locally
(`# credo:disable-for-next-line Check.Name` with a reason) and mention it in the commit message.

## Testing

- Unit: byte-exact vectors (captured from Telethon/mtcute or the spec), property tests (`stream_data`, test-only in
  `telixir_tl`, `telixir_mtproto`, `telixir`) for TL round trips, a fake transport for session logic. All test modules use
  `async: true` unless they truly share global state (Credo enforces passing `:async`).
- E2E: tagged `@tag :telegram_e2e`, run against test DCs (phones `99966XYYYY`, login code `XXXXX`, X = DC 1-3).
  Excluded by every `test_helper.exs`; run them with `mix test.e2e`. Since October 2026 the test
  DCs reject the documented code for 99966 numbers (`PHONE_CODE_INVALID`, a Telegram-side
  change), so the login flow is checked on production with your own account:
  `mix run apps/telixir/scripts/live_login.exs` (interactive, run by a human, never in CI).
- Benchmarks: `benchee` (dev-only, root). Scripts in `bench/`, run with `mix run bench/<name>.exs`.
- Core changes on hot paths come with a benchmark (see `core-performance`).
