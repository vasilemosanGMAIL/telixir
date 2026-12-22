# Updating the TL layer

Telegram's API changes in numbered **layers**. The client is built for one: `Telixir.TL.Api.layer/0`
(232 now), from TDLib's copy of the schema in `apps/telixir_tl/schema/`. It sends that number with
every connection (`invokeWithLayer`), and Telegram answers in that layer's shapes, so an old
layer keeps working. Update to use new fields and methods, or when Telegram retires the old
one.

A new layer is at least a minor release (see `CHANGELOG.md`): fields are renamed or retyped
between layers, and raw `Telixir.invoke/3` requests follow them.

## 1. Get the schema

From a newer [TDLib](https://github.com/tdlib/td) commit, take:

- `td/generate/scheme/telegram_api.tl` → `apps/telixir_tl/schema/telegram_api.tl`
- `td/generate/scheme/mtproto_api.tl` → `apps/telixir_tl/schema/mtproto_api.tl`
- the layer: `MTPROTO_LAYER` in `td/telegram/Version.h` at the same commit

TDLib's copy is used because its license (Boost 1.0, `apps/telixir_tl/schema/LICENSE_1_0.txt`) allows
closed-source and commercial use. Keep the files unmodified.

## 2. Change the layer number

| File | What |
|---|---|
| `apps/telixir_tl/lib/telixir/tl/api.ex` | `layer:` in `use Telixir.TL.Schema`, and the layer in the moduledoc |
| `apps/telixir_tl/schema/README.md` | the commit and the layer |
| `apps/telixir_tl/README.md` | the layer in the module table |
| `apps/telixir_tl/test/telixir/tl/api_test.exs` | the expected `Telixir.TL.Api.layer()` |

If TDLib added helper functions that reuse another function's id (like the `*Prefix` ones),
add them to the `:skip` list in `api.ex`: the CRC test in step 3 names them.

## 3. Check the codec

```sh
mix compile --force   # regenerates Telixir.TL.Api; compile time is a budget, compare it with before
cd apps/telixir_tl && mix test
```

- **CRC32:** every explicit id must be the CRC32 of its definition (`schema_test.exs`). A new
  mismatch is either a TDLib-only helper (skip it) or a typo in the file.
- **Round trips:** every combinator is encoded and decoded by property tests.
- **Telethon vectors:** objects serialised by Telethon, decoded and re-encoded byte for byte.
  They only cover constructors whose ids didn't change. If Telethon has caught up with the new
  layer, regenerate them (`apps/telixir_tl/test/support/telethon_vectors.py`, in a throwaway virtual
  environment).

## 4. Check the client

The client builds and matches TL objects by name and field. A field renamed or retyped in the
new layer shows up as:

- a request the client builds that lacks a field the new layer requires fails when it's
  encoded, and a field the new layer dropped is left out without a word (the client's own
  requests skip `Telixir.TL.Check`, which only checks what users pass to `Telixir.invoke/3`);
- a `FunctionClauseError` or a `nil` field where the client reads an answer.

So diff the old and new `telegram_api.tl` for every constructor and method that
`apps/telixir/lib` names. This lists them (about 150):

```sh
grep -rhoE ':"[a-zA-Z]+\.[a-zA-Z]+"|_: :[a-zA-Z]+' apps/telixir/lib | sed 's/^_: //' | sort -u
```

Then:

```sh
mix precommit                 # every gate, every app's tests against the fake Telegram
mix test.live                 # the live suite on your own account (never in CI)
```

The fake Telegram in `apps/telixir/test/support/` answers in the client's own TL shapes,
so it passes even where real Telegram would answer differently: the live suite is the real
check.

## 5. Record it

Add the new layer under **Unreleased** in `CHANGELOG.md`, with any change users of
`Telixir.invoke/3` will notice (renamed fields in the methods they're likely to call).
