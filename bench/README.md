# Benchmarks

Run from the umbrella root with the pinned Elixir/OTP versions in `.tool-versions`. What we
measured is in [RESULTS.md](RESULTS.md); scripts write their own output to `bench/results/`, which
git ignores.

## Local end-to-end load

```sh
mix run bench/e2e_load.exs
```

This runs **three trials of seven scenarios**, with two seconds of closed-loop load per
scenario. Connection warmup, ACK draining, cleanup and recovery probes add time outside
those two seconds. Expect roughly one to two minutes on a laptop.

It exercises the public `Telixir.invoke` path: registry lookup, TL encoding, session admission,
AES-IGE encryption, intermediate TCP framing, loopback transport, fake-server decryption
and TL decoding, encrypted `rpc_result`, client validation and caller-side decoding.

The responder binds only to `127.0.0.1`, uses an ephemeral port and synthetic cached auth
keys, and requires no Telegram credentials. Fake accounts share one synthetic auth key;
sessions are independent. Each account has its own client, session,
storage and connection. Cached keys deliberately exclude login, RSA/DH and SRP; these
are encrypted RPC load tests, not login benchmarks. The fake server uses the existing
`Telixir.TL.Defaults` test helper to construct `help.getConfig` startup replies.

### Scenarios

| Scenario | Accounts | Concurrent callers | Behavior |
|---|---:|---:|---|
| healthy_single | 1 | 1 | Baseline round-trip latency |
| healthy_shared | 1 | 16 | Contention on one session |
| healthy_accounts | 16 | 16 | One caller per account |
| healthy_busy | 16 | 64 | Four callers per account |
| timeouts | 16 | 64 | Server consumes RPCs without answering; 100 ms call deadlines |
| reconnect | 16 | 64 | Server closes each session once, before answering; retries use the normal reconnect path |
| overload | 1 | 64 | Silent server, session capacity 8, 100 ms deadlines; excess callers receive overload errors |

Requests are `help.getAppConfig` with a unique hash. Responses echo the hash and include
a synthetic 1 KiB JSON string. Every success checks both the correlation hash and payload.
The response size is configurable; requests themselves are small. Replay of this read-only
request is safe and does not establish exactly-once behavior for mutating RPCs.

Every case warms each account, drains ACKs, and takes a baseline after explicit client GC.
It then measures load, waits for expired requests and ACKs to drain, restores the responder,
checks one successful recovery RPC per account, and records memory after another drain/GC.
No per-request packet history or raw latency list is retained by the server or collector.

### Output and options

Timestamped results go to `bench/results/e2e_load/<UTC timestamp>/`:

- `summary.md`: throughput, success/failure counts, successful latency percentiles and maximum bound,
  sampled peak client memory and memory after recovery.
- `results.json`: all trials, separate success/all-call latency percentiles, error counts,
  server received/answered/silenced/disconnected counts, before/peak/after memory,
  recovery-probe duration, VM GC deltas, and post-load/recovery queue sizes.
- `<trial>-<scenario>.json`: written after each case so partial runs retain completed results.

The command exits unsuccessfully if healthy calls fail, faults do not occur as intended,
request/caller/waiting/ACK queues fail to drain, unexpected errors occur, or recovery fails.

```sh
# Short verification run; reconnect still waits for the normal ~1 s backoff.
mix run bench/e2e_load.exs --duration-ms 200 --trials 1

# Longer runs, or larger response payloads (maximum 1 MiB).
mix run bench/e2e_load.exs --duration-ms 10000 --trials 3 --payload-bytes 65536

# Fixed output directory and memory-sampling interval in milliseconds.
mix run bench/e2e_load.exs --output bench/results/my-machine --sample-ms 25

# Only some scenarios (repeatable), e.g. for paired A/B runs in alternating fresh VMs.
mix run bench/e2e_load.exs --scenario healthy_single --scenario healthy_busy

# Opt-in upload scenarios: upload.saveFilePart with a random part (default 512 KiB, Telegram's
# maximum) that the server checks byte for byte. upload_single is 1 x 1; upload_accounts is
# 16 x 16. The client encrypts large messages and the server only decrypts them.
mix run bench/e2e_load.exs --scenario upload_single --scenario upload_accounts --part-bytes 524288

# Regression checks for histograms, correlation, faults, recovery, cleanup and the soak.
mix run bench/load_test.exs
```

To compare a variant of a module without editing the repository, load it with
`mix run -r path/to/variant.exs bench/e2e_load.exs ...` (the variant file sets
`Code.compiler_options(ignore_module_conflict: true)` and redefines the module), and
alternate A and B runs in fresh VMs.

## Where the time goes (profiling)

```sh
mix run bench/e2e_profile.exs --accounts 16 --workers 64 --output bench/results/profile.json
```

Profiling is kept **separate from the timed runs**: it slows the VM down. With the same fake
server and closed-loop callers, it runs four phases, each on fresh load:

- `msacc`: scheduler utilisation and busy time split into Erlang code, port I/O, GC, aux and
  other.
- Reductions per RPC by process kind (callers, client processes, fake server, sampler), and
  GC count and words reclaimed per RPC.
- Per-RPC cost in one process: client-side and server-side µs and reductions, with no
  contention.
- `:tprof` call time by process group, with top modules and functions (`--tprof-ms`).
  tprof inflates small, frequent calls; read it as shares.

Two scaling scripts explain why CPU per RPC grows under load:

```sh
# Parts of one RPC, from 1 process to all schedulers.
mix run bench/parallel_scaling.exs --output bench/results/parallel_scaling.json

# Individual :crypto calls (context creation versus reuse, hashing).
mix run bench/crypto_contention.exs --output bench/results/crypto_contention.json
```

## Crypto against Telethon and mtcute

`bench/reference/` runs the same MTProto crypto workloads on one shared fixture in this library,
Telethon (with and without `cryptg`) and mtcute:

- IGE on 1 KiB and 64 KiB;
- SHA-256 of 1 KiB;
- a full message encrypt and decrypt;
- encrypt + decrypt round trips over 1–24 parallel workers.

Every run cross-checks the outputs, including our decryption of each library's encrypted
message. Telethon and mtcute are installed in throwaway environments, never as project
dependencies; the script headers show how.

```sh
mix run bench/reference/crypto_compare.exs --mode fixture --dir DIR
mix run bench/reference/crypto_compare.exs --mode run --dir DIR
venv/Scripts/python -I bench/reference/crypto_compare.py --dir DIR --backend cryptg
venv/Scripts/python -I bench/reference/crypto_compare.py --dir DIR --backend python
node bench/reference/crypto_compare.mjs --dir DIR --modules <folder>/node_modules
mix run bench/reference/crypto_compare.exs --mode summary --dir DIR
```

## Idle accounts and chats

```sh
mix run bench/account_memory.exs --accounts 1000 --output bench/results/accounts_1000.json
mix run bench/account_memory.exs --chats 1000
```

`--accounts N` connects N accounts to the same fake server and leaves them idle. It reports,
by process kind, how many processes there are, how many are hibernated and their memory,
plus the peer cache's ETS tables, the sockets and the VM's memory against a baseline. There
are three snapshots: just connected, idle at 45 s, and just after the keepalive ping at
62 s. Each run takes about 65 s; run one count per VM.

`--chats N` measures what an account keeps per chat, with no network: a `Telixir.Handler`'s
router and workers, the peer cache, and the updates engine's state per channel.

The fake server answers keepalive pings and `get_future_salts`, and keeps idle connections
for 75 s as Telegram does.

## Same-account soak

```sh
mix run bench/e2e_soak.exs --cycles 30 --output bench/results/soak
```

`e2e_load.exs` starts fresh accounts for every case, so it can't show slow growth. The
soak keeps the same accounts and server for every cycle. Each cycle runs:

1. Healthy load (`--healthy-ms`).
2. A silent server with 100 ms deadlines (`--silent-ms`).
3. A forced reconnect of every account (`--reconnect-ms`, or `--no-reconnect`).
4. Optionally, RPC 500 responses (`--server-error-ms`, disabled by default), including
   the two automatic retries. The server count must equal three attempts per failed call.
5. A recovery call per account.
6. A drain and a whole-VM GC before the snapshot.

Defaults are 20 cycles, 16 accounts and 32 callers.

It fails if any of these happens:

- A phase misbehaves.
- A queue doesn't drain.
- One of these counts changes between cycles: processes, ports, session monitors, session
  mailboxes, server connections or registry entries.

Memory (client and session processes, VM total, binary, process and ETS) is reported with
baseline, first, last, min, max and a least-squares slope over cycles 2..N. Cycle 1
includes one-off warmup growth. Each snapshot also lists the top holders of referenced
binaries by process kind, which separates process-held binaries from socket buffers.

### Extended resilience runs

```sh
# Pending calls on a killed session, unaffected accounts under RPC traffic, and
# 1,000 handler updates with 20 synthetic callback exceptions.
MIX_ENV=test mix run bench/resilience_faults.exs bench/results/resilience_faults

# About two hours: 64 accounts, 128 callers, same accounts for all 120 cycles.
MIX_ENV=test mix run bench/e2e_soak.exs --cycles 120 --accounts 64 --workers 128 \
  --healthy-ms 55000 --silent-ms 1000 --reconnect-ms 1500 --server-error-ms 1000 \
  --output bench/results/resilience_long
```

Run measurements without other builds or benchmarks. No real Telegram accounts are used.
The fault probe requires all 16 interrupted calls to return a network error, replacement
client/session processes to answer again, every other account to keep succeeding, and
all 980 non-crashing handler callbacks to complete. Handler updates enter the subscriber
boundary directly; this does not exercise update transport, gap recovery or delivery
across a process restart. The long soak exercises socket reconnects, not process kills.
Expected callback failures are logged with synthetic data only.

Each cycle is persisted immediately; `soak.json` is written after completion. A process
exit or incomplete run is not a successful soak. Memory slopes are observations, not a
pass/fail leak detector; VM totals also include the runner's accumulated cycle reports.
Three cycles validate the harness but cannot establish long-term memory stability.

### Reading the numbers

- This is **closed-loop load**: each caller waits for its result before submitting the next
  request. It can hide queueing latency under overload (coordinated omission); it is not
  an open-loop arrival-rate or production capacity test. Overload errors back off for 1 ms
  outside the latency timer to avoid a rejection spin loop consuming the VM.
- Throughput uses actual elapsed load time, including calls finishing after the target
  duration. Startup, ACK draining, recovery probes and explicit GC are excluded.
- Histograms have bounded bucket storage and return rounded-up nearest-rank percentile
  bounds: 1 µs resolution below 100 µs, then 10/100/1000/10000/100000 µs buckets.
  Successful percentiles exclude timeouts and rejections; all-call percentiles include them.
  The reported maximum is also a rounded-up bucket bound. Rare reconnect stalls can be
  invisible at p99 when fewer than 1% of calls are affected; inspect the maximum too.
- Memory is sampled every 25 ms by default. The observed peak can miss shorter spikes.
  Client memory sums client/session/storage process memory; off-heap binary memory is
  reported separately at the VM level and cannot be attributed to individual clients here.
- VM memory and GC include the fake server, workers, metrics collection, and prior result
  records. Post-recovery client memory is live process memory after explicit GC, not a
  promise that the VM returns RAM to the OS. Compare repeated trials before claiming a leak.
- Fake-server request processing and client encryption share the same VM and CPU. This can
  cap measured throughput. Move the load/server component to a separate host for production
  sizing; these initial numbers characterize the combined local harness.
- Keep the machine plugged in, power mode consistent, and other heavy workloads stopped.
  Compare machines with the same workload and settings. Run longer trials before drawing conclusions from small differences.

## Microbenchmarks

```sh
mix run bench/tl_codec.exs
mix run bench/mtproto_crypto.exs
mix run bench/tl_vectors.exs
mix run bench/session_bookkeeping.exs
mix run bench/session_containers.exs
mix run bench/updates_engine.exs
mix run bench/transport_receive.exs
mix run bench/transport.exs
mix run bench/peers.exs
mix run bench/handler.exs
```

`updates_engine.exs` measures the updates engine per update: decoding the bytes the session
hands over, and `Telixir.Client.Updates.Sync` putting each update in order, with updates arriving
in order or shuffled within windows of 8, plus channel posts over 100 channels with the peer
cache (`Telixir.Client.Peers`).

`handler.exs` measures `Telixir.Handler`: routing each update to its chat's worker, building the
`Telixir.Message` and running the callback, next to a plain `Telixir.subscribe/1` receiver, and with
`handle_delete/2`, which makes the router remember each message's chat.

`text.exs` measures formatting (`Telixir.Text`): parsing Markdown and HTML at run time, a sigil
parsed at compile time, the builders, turning a message back into markup, and counting UTF-16
units next to converting with `:unicode`.

`conversations.exs` measures what open conversations cost the updates engine: delivering
updates through `Telixir.Client.Subscribers` with none open, and with one open; then
`Telixir.Client.Conversations.open?/1` alone, with 1,000 conversations open in other clients.

`upload.exs` measures uploading files in 512 KB parts, 1, 4 or 8 at a time, from memory and
streamed from disk, through the real encrypted path to the local fake server.

`stream_chunks.exs` measures cutting a stream's chunks (4 KiB, 64 KiB, 1 MiB) into upload
parts (`Telixir.Client.Upload.Source`), next to the earlier way that appended each chunk to a
binary.

`storage_save.exs` measures saving a session with `Telixir.Storage.File`: `save/2`, which syncs to
disk before the rename, next to `save_progress/2`, which doesn't.

`storage_peers.exs` measures saving one changed peer with `Telixir.Storage.File`, which rewrites
the whole peers file, with 1,000 to 50,000 peers saved, and opening that file alone.

`peers.exs` measures the peer cache (`Telixir.Client.Peers`): storing the users and chats of an
update, next to an earlier version of it, and finding a peer by username or id.

`session_bookkeeping.exs` also measures `Telixir.MTProto.Session.Seen`, the check that drops server
message ids already handled, alone and inside `Telixir.MTProto.Session.Inbox.handle/2`.

`transport_receive.exs` frames socket chunks into packets with `Intermediate.feed/2` and
with the previous `split(buffer <> bytes)`, side by side: large frames in 9 KiB and 64 KiB
chunks, and small frames.

`transport.exs` measures `Telixir.MTProto.Transport` per packet, both ways: the plain transport next
to the bare framing it replaced, obfuscated, and padded (MTProxy `dd`), for a 128-byte
request and a 512 KiB upload part.

These isolate codec, crypto and bookkeeping costs. They complement the load test rather
than predicting full RPC throughput on their own. Preserve raw results and record machine,
runtime versions, settings, and whether the working tree differs between comparisons.
