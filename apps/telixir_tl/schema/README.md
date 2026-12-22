# Vendored TL schemas

| File | Source | Licence |
|---|---|---|
| `telegram_api.tl` | [tdlib/td](https://github.com/tdlib/td) `td/generate/scheme/telegram_api.tl` | Boost Software License 1.0 (`LICENSE_1_0.txt`) |
| `mtproto_api.tl` | [tdlib/td](https://github.com/tdlib/td) `td/generate/scheme/mtproto_api.tl` | Boost Software License 1.0 (`LICENSE_1_0.txt`) |

- Commit: `4c6377aa7386c39217878a9a56d581922ad37ca4` (October 2026)
- API layer: 232 (`MTPROTO_LAYER` in `td/telegram/Version.h` at that commit)

TDLib is used instead of Telegram Desktop's copy because its licence allows use in closed-source
and commercial projects. The files are unmodified; `Telixir.TL.Api` and `Telixir.TL.MTProto` skip the few
TDLib-only helpers (see their `:skip` lists).

## Updating to a new layer

See the guide, `guides/updating-the-tl-layer.md` (in the docs: "Updating the TL layer").
