# telixir_tl

Telegram's Type Language in Elixir: a schema parser, code generated from it at compile time, and
functions that encode and decode every object of Telegram's API and of MTProto. It opens no
connection and has no dependencies.

**You need it on its own** to read or write Telegram's binary objects: to inspect captured traffic, or
to build a client of your own. To send messages, use [`telixir`](https://hexdocs.pm/telixir), which
brings this package with it.

## Installation

```elixir
{:telixir_tl, "~> 0.3.0"}
```

It needs Elixir 1.18 or later on OTP 27 or later. The first compilation takes a while: it generates
code for thousands of constructors.

## Example

An object is a map with its constructor's name under `:_`:

```elixir
iex> Telixir.TL.Api.decode(<<0x4C, 0xA5, 0xE8, 0xDD, 7::little-64, 9::little-64>>)
{:ok, %{_: :inputPeerUser, user_id: 7, access_hash: 9}}

iex> Telixir.TL.Api.encode(%{_: :"help.getConfig"}) |> IO.iodata_to_binary()
<<0x6B, 0x18, 0xF9, 0xC4>>
```

| Module | Role |
|---|---|
| `Telixir.TL.Api` | API layer 232 (`schema/telegram_api.tl`) |
| `Telixir.TL.MTProto` | MTProto service objects (`schema/mtproto_api.tl`) |
| `Telixir.TL.Schema` | Parser and `use Telixir.TL.Schema` code generator |
| `Telixir.TL.Binary` | Primitive types on the wire |
| `Telixir.TL.Codec` | Runtime helpers behind the generated modules |

Where the schemas come from, and how to update the layer: the
[schema folder](https://github.com/vasilemosanGMAIL/telixir/tree/main/apps/telixir_tl/schema) in the repository.

## Stability

The API of `Telixir.TL.Api` and `Telixir.TL.MTProto` is public: it changes only in a minor version
before 1.0, with a note in the [changelog](https://github.com/vasilemosanGMAIL/telixir/blob/main/CHANGELOG.md). Their objects follow
Telegram's schema, and a new layer can rename or remove fields. It's released together with the other
Telixir packages, under one version.

## Tests

Tests check every explicit constructor id against its CRC32, round-trip every combinator with
generated values, and decode and re-encode 1,987 objects serialised by Telethon
(`test/support/telethon_vectors.py`).
