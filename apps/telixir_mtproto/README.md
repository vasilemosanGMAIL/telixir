# telixir_mtproto

Telegram's MTProto 2.0 in Elixir, on OTP's `:crypto` only (no NIFs): the auth key exchange, the
encryption of every message, the transports, and a session that sends requests and routes their
answers.

**Most applications want [`telixir`](https://hexdocs.pm/telixir) instead.** It adds accounts, login,
storage, updates and messages, and brings this package with it. Use this one directly to build another
kind of client, and see [Stability](#stability) first.

## Installation

```elixir
{:telixir_mtproto, "~> 0.3.0"}
```

It needs Elixir 1.18 or later on OTP 27 or later.

## Example

One session is one encrypted connection to a Telegram DC. The first start creates an auth key. The
first request on a connection says which app it is, with your `api_id` from
[my.telegram.org](https://my.telegram.org):

```elixir
alias Telixir.MTProto.Session

{:ok, session} = Session.start_link(host: {149, 154, 167, 50}, dc: 2)

request = %{
  _: :invokeWithLayer,
  layer: Telixir.TL.Api.layer(),
  query: %{
    _: :initConnection,
    api_id: api_id,
    device_model: "My server",
    system_version: "Linux",
    app_version: "1.0",
    system_lang_code: "en",
    lang_pack: "",
    lang_code: "en",
    query: %{_: :"help.getNearestDc"}
  }
}

{:ok, %{_: :nearestDc, nearest_dc: dc}} = Session.invoke(session, request)
```

The process that started the session receives the new key as
`{:telixir_mtproto, session, {:auth_key, key}}`. Once an account logs in, that key is its login: store
it like a password, and pass it as `:auth_key` next time.

The parts work without a connection too:

```elixir
iex> key = :binary.copy(<<1>>, 32)
iex> iv = :binary.copy(<<2>>, 32)
iex> encrypted = Telixir.MTProto.Crypto.IGE.encrypt("sixteen byte msg", key, iv)
iex> Telixir.MTProto.Crypto.IGE.decrypt(encrypted, key, iv)
"sixteen byte msg"
```

## Modules

| Module | Role |
|---|---|
| `Telixir.MTProto.Session` | One encrypted connection to a DC (`:gen_statem`): requests, acks, salts, reconnects |
| `Telixir.MTProto.Handshake` | Creates an auth key with a DC (PQ, RSA, Diffie-Hellman) |
| `Telixir.MTProto.EncryptedMessage` | Encrypts and decrypts messages with an auth key |
| `Telixir.MTProto.Crypto.*` | AES-IGE, padding, PQ factoring, RSA, DH checks, SRP for 2FA |
| `Telixir.MTProto.Transport` | Intermediate framing, obfuscation, SOCKS5 and fake-TLS MTProxy |

## What it doesn't do

Temporary keys (perfect forward secrecy), and the WebSocket and HTTP transports.
[What is supported](https://hexdocs.pm/telixir/protocol-support.html) has the whole list.

## Stability

The modules of this package are internals of Telixir: they can change in any release, a patch version
included. If you depend on them directly, pin the exact version (`"== 0.3.2"`). It's released together
with the other Telixir packages, under one version. Changes are in the
[changelog](https://github.com/vasilemosanGMAIL/telixir/blob/main/CHANGELOG.md), and benchmarks in the
[repository](https://github.com/vasilemosanGMAIL/telixir/tree/main/bench).
