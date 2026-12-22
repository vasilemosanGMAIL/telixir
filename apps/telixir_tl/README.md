# telixir_tl

Telegram Type Language for the Elixir MTProto client: a schema parser, compile-time code
generation, and binary encoding and decoding of every API and MTProto object.

```elixir
iex> {:ok, peer} = Telixir.TL.Api.decode(<<0x4C, 0xA5, 0xE8, 0xDD, 7::little-64, 9::little-64>>)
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

Schema sources and how to update the layer: [`schema/README.md`](schema/README.md).

Tests check every explicit constructor id against its CRC32, round-trip every combinator with
generated values, and decode and re-encode 1,987 objects serialised by Telethon
(`test/support/telethon_vectors.py`).
