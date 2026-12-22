# telixir_mtproto

Telegram's MTProto 2.0 for the Elixir client, on OTP's `:crypto` only (no NIFs): the
encryption of every message, the auth-key exchange, the transports, and the encrypted
session that sends requests and routes their answers.

| Module | Role |
|---|---|
| `Telixir.MTProto.Session` | One encrypted connection to a DC (`:gen_statem`): requests, acks, salts, reconnects |
| `Telixir.MTProto.Handshake` | Creates an auth key with a DC (PQ, RSA, Diffie-Hellman) |
| `Telixir.MTProto.EncryptedMessage` | Encrypts and decrypts messages with an auth key |
| `Telixir.MTProto.Crypto.*` | AES-IGE, padding, PQ factoring, RSA, DH checks, SRP for 2FA |
| `Telixir.MTProto.Transport` | Intermediate framing, obfuscation, SOCKS5 and fake-TLS MTProxy |

Applications use it through the `Telixir` client (`apps/telixir`). Benchmarks of the crypto and
message paths are in the repository, under `bench/`.
