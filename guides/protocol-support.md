# What is supported

Telixir implements the parts of MTProto 2.0 and of Telegram's API that a client for accounts and bots
needs. It doesn't implement all of either. This page says which parts, and how each was checked.

- **Live**: used against the real Telegram. The last full run of the live suite was on 22 December
  2026, with a user account, on the code of 0.3.0. It starts from a saved session, so it
  doesn't check a login.
- **Offline**: covered only by tests against fake servers, or byte for byte against other clients.
  It follows Telegram's documentation, and may still meet something unexpected on the real servers.
- **No**: not implemented.

## Protocol

| | |
|---|---|
| Auth key exchange, message encryption, salts, acks, containers, gzip | Live |
| Reconnecting, sending unanswered requests again | Offline |
| Asking for an answer the server only announced (`msg_detailed_info`) | Offline |
| Answering `msgs_state_req` and `msg_resend_req` | Offline |
| Refreshing the server's addresses, IPv6 first when asked (`force_try_ipv6`) | Offline |
| Temporary keys and perfect forward secrecy (`auth.bindTempAuthKey`) | No |
| Cancelling a request at the server (`rpc_drop_answer`), `destroy_session` | No |

The account's permanent key encrypts the traffic. Without temporary keys, whoever gets that key can
also read traffic recorded earlier, so [keep sessions secret](accounts-and-storage.md#choosing-a-storage).

A request that was sent and not answered before the connection dropped is sent again, as a new
message. If the server had already run it, it can run twice. Sent messages are safe: they carry a
`random_id`, and Telegram drops the second one. For other requests that must not repeat, check the
result before you retry.

## Connections

| | |
|---|---|
| TCP, intermediate framing | Live |
| TCP, obfuscated | Offline |
| SOCKS5 proxies | Offline |
| MTProxy: plain, `dd` and fake-TLS (`ee`) secrets | Offline |
| TCP, abridged and full framing | No, and not needed: the server takes any of them |
| WebSocket, HTTP and HTTPS | No |
| UDP | No |

## API

| | |
|---|---|
| Any method of layer 232, through `Telixir.invoke/3` | Checked against the schema before it's sent |
| Login by QR code, by code, with 2FA, by bot token | See below |
| Messages, albums, documents, formatting, history, forwards, pins, reactions, chat list | Live |
| Uploads, and downloads from another DC | Live |
| Downloads from CDN DCs | Offline |
| Updates in order, with gaps filled | Offline, beyond what the live suite receives |
| Updates that come during a login | Offline |
| Groups, members, invites | Offline |
| Secret chats (end-to-end encrypted) | No |
| Voice and video calls | No |
| Helpers for payments, stories, stickers and the rest | No: use `Telixir.invoke/3` |

Login isn't in the live suite, which starts from a saved session. A script checks it by hand
(`apps/telixir/scripts/live_login.exs`). Telegram often doesn't deliver login codes to third-party
apps, so use a QR code.

## Long runs

Load for hours was tested against a fake server, not with a real account.
[The benchmark results](../bench/RESULTS.md) say what was measured, and how.
