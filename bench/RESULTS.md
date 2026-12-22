# Benchmark results

What the client measured on two machines in December 2026, before its first public release.
The numbers describe these machines and this synthetic setup. They are not a promise for
production, and nothing here talked to Telegram: the client ran against a fake server in the
same VM, over loopback, with cached keys. [bench/README.md](https://github.com/vasilemosanGMAIL/telixir/blob/main/bench/README.md) explains the scenarios
and how to run them yourself.

| | Mac | Windows |
|---|---|---|
| CPU | Apple M1 Pro, 10 schedulers | Intel Core Ultra 9 275HX, 24 schedulers |
| Memory | 32 GB | 64 GB |
| Power | battery | mains |
| Runtime | Elixir 1.20.5, OTP 29.1.2 | Elixir 1.20.5, OTP 29.1.2 |
| Date | 15 December 2026 | 15 December 2026 |

## Encrypted requests

`bench/e2e_load.exs`, small requests with 1 KiB answers. Median of three trials, 10 s each on
the Mac and 2 s each on Windows. Client and fake server share the CPU.

| Scenario | Accounts / callers | Mac, requests/s | Mac, p99 | Windows, requests/s | Windows, p99 |
|---|---|---:|---:|---:|---:|
| healthy_single | 1 / 1 | 10,591 | 0.17 ms | 6,297 | 0.41 ms |
| healthy_shared | 1 / 16 | 31,295 | 0.70 ms | 22,794 | 1.2 ms |
| healthy_accounts | 16 / 16 | 52,746 | 0.51 ms | 19,795 | 1.7 ms |
| healthy_busy | 16 / 64 | 80,419 | 1.7 ms | 51,455 | 2.4 ms |
| reconnect | 16 / 64 | 70,396 | 1.8 ms | 26,109 | 2.1 ms |

Uploads of 512 KiB parts on the Mac: 130 parts/s for one caller, 1,035 parts/s for 16 accounts.

These are closed-loop tests: a caller waits for its answer before it sends again, so they hide
queueing under overload. Telegram's own limits are far lower than any of these rates.

## Crypto next to Telethon and mtcute

`bench/reference/`, µs per operation on the Mac, lower is better. Every run checked that each
library could read the others' messages.

| Workload | Telixir | Telethon + cryptg | mtcute (WASM) |
|---|---:|---:|---:|
| AES-IGE encrypt, 1 KiB | 3.14 | 23.5 | 6.20 |
| AES-IGE decrypt, 1 KiB | 11.6 | 24.1 | 6.32 |
| AES-IGE encrypt, 64 KiB | 136 | 1,446 | 377 |
| AES-IGE decrypt, 64 KiB | 603 | 1,488 | 378 |
| Whole message, encrypt 1 KiB | 5.30 | 27.8 | 11.0 |
| Whole message, decrypt 1 KiB | 15.3 | 27.5 | 9.80 |

- **Decryption is our slow side**: OTP has no AES-IGE, and decryption can't be turned into one
  CBC call as encryption can. mtcute decrypts faster.
- **On Windows, Telethon with cryptg was faster than Telixir**: 1.58 µs against 3.38 µs to
  encrypt 1 KiB, and 1.56 µs against 15.2 µs to decrypt it. cryptg was about 15 times slower on
  the Mac than on Windows, probably because it has no hardware AES path on arm64 (not
  verified). Don't read the Mac column as a general ranking.
- Versions on the Mac: Telethon 1.45.0, cryptg 0.6.0, mtcute 0.32.7, Node 24.15.0, Python
  3.13.17.

## Idle accounts

`bench/account_memory.exs` on Windows, 16 December 2026, with 1,000 and 3,000 accounts. An idle
account takes **about 17 KB** in the library: 9.75 KB of processes, 6.6 KB of peer cache and 0.8
KB of binaries. It grows linearly with the number of accounts. The socket and the storage
process come on top.

## Endurance

`bench/e2e_soak.exs` on the Mac, 17 December 2026: 64 accounts, 128 callers, 120 cycles of
healthy load, silence, forced reconnects and server errors, with the same accounts throughout.

- 426 million successful calls. After every cycle the queues drained and the number of
  processes, sockets and registry entries was the same.
- The client's process memory stayed between 1.75 and 2.05 MiB and ended slightly below where
  it started.
- The machine slept during the first 34 cycles. The last 86 ran for 88 minutes without a break,
  so this isn't a two-hour uninterrupted run.

It shows no leak in this scenario. It doesn't replace a long run against real Telegram, which
hasn't been done.

## Containers in the session

`bench/session_containers.exs` on the Mac, 22 December 2026: 1,000 small updates in containers of
10, classified, acked and checked against the ids already handled, without decryption.

| | Time | Memory |
|---|---|---|
| Only the container's id checked | 160 µs | 0.66 MB |
| Each inner message's id checked too | 266 µs | 1.04 MB |

That's 0.1 µs more a message, accepted because the session must know which messages it has: it may
ack an announced answer only if it was received. Messages outside containers cost the same as before.

## Windows and many schedulers

On Windows the client stops scaling at about 8 parallel workers. The VM has no carrier cache for
binaries there, and the flag `+MBmmbcs 1024` helps: with it, 24 workers did 4.7 times more message
round trips. On both machines, creating crypto contexts and one-shot hashing top out at about 2 to
4 million calls a second, whatever the number of cores; the likely cause, a lock inside OpenSSL 3,
is an inference from the numbers.

## Limits

- One run per machine, and the Mac was on battery. Small differences mean nothing.
- The source was the development version of that day, not a tagged release.
- The raw output files aren't in the repository. Run the scripts to get your own.
