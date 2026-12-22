---
name: core-performance
description: Performance-first rules for the library core (TL encode/decode, MTProto crypto, transports, session/:gen_statem, updates engine, storage, file transfer). Load before writing, reviewing or refactoring any code under apps/telixir_tl, apps/telixir_mtproto, or the internals of apps/telixir, and before choosing a data structure or dependency for them.
---

# Core performance rules

The core runs for thousands of accounts in one node and touches every byte Telegram sends. Goal: **least work per
byte and per message, least memory per account**, while staying readable. Measure, don't guess.

## 1. Choosing a data structure

Work down this list and stop at the first that fits:

1. **Pattern matching / function clauses**: dispatch on constructor IDs, message types, states. Compiles to jump
   tables; beats any runtime lookup.
2. **OTP built-ins**:

   | Need | Use | Avoid |
   |---|---|---|
   | Key/value in one process | `map` (small maps ≤ 32 keys are flat and fastest) | keyword lists for > ~10 keys |
   | FIFO (outbound queue, pending acks) | `:queue` | `list ++ [x]` |
   | Ordered keys, range / min / max (msg_id windows, pts gaps) | `:gb_trees` / `:gb_sets` | sorting a list each time |
   | Shared read-mostly, many readers (peer access_hash cache, DC config) | ETS `:set`, `read_concurrency: true`; `write_concurrency: :auto` if many writers | a GenServer every reader must call |
   | Shared counters (stats, rate limits) | `:counters` / `:atomics` | GenServer state |
   | Global config that almost never changes | `:persistent_term` (each write triggers a global GC; never write on a hot path) | ETS for constants |
   | Fixed-size indexed array | tuple (`elem/2`) or `:array` | `Enum.at/2` on lists |
   | Bit sets / flags | integers with `Bitwise` | lists of atoms |

3. **A pure Elixir/Erlang Hex package**: search Hex, then verify it has **no NIF anywhere in its tree** (no `c_src/`,
   `native/`, `Makefile`, `CMakeLists.txt`, `:elixir_make`, `rustler`, or `:erlang.load_nif` call). Check it's
   maintained, and benchmark it against the in-house option.
4. **Write it in-house**: a small focused module with property tests and a benchmark.

Record the choice and the reason in the `@moduledoc` when it isn't obvious.

## 2. Binaries (the hot path)

- **Parse with binary pattern matching in function heads**, passing `rest` straight to the next call. That keeps the
  compiler's match-context optimisation, but only if **every clause of the loop begins with a binary match**. A
  clause such as `loop(0, rest, acc)` that passes the binary through unmatched turns the optimisation off for the
  whole function ("does not begin with a suitable binary match"), wherever the binary sits in the argument list.
  Don't store `rest` in a struct or tuple mid-loop either. Check with `ERL_COMPILER_OPTIONS=bin_opt_info mix compile`.
- **Counted sequences of fixed-size items** (TL `Vector<int|long|double|int128|int256>`): validate the length and
  cut the exact slice first (`<<body::binary-size(^size), rest::binary>>`, pin `^size`), then use a binary
  comprehension `for <<x::little-signed-64 <- body>>`. Measured on 10k `long`s: comprehension 227 µs / 0.27 MB;
  slice + recurse until `<<>>` 299 µs / 0.39 MB; counter-driven recursion 568–765 µs / 1.05 MB (not optimised).
- **Variable-size items** (`Vector<User>`, objects): each element decoder returns `{value, rest}`, a sub-binary per
  *object*, which is acceptable. Never per primitive field: inline primitive fields into the object's clause head.
- **Build output as iodata** (nested lists of binaries/bytes). `:gen_tcp.send/2` and `:crypto` accept iodata; call
  `IO.iodata_to_binary/1` only where a flat binary is really required (e.g. before hashing or encrypting a whole
  message).
- Appending `<<acc::binary, x::binary>>` in a loop is fine (the runtime optimises it) as long as `acc` isn't shared.
- Binaries > 64 bytes are reference-counted and shared between processes without copying. A **sub-binary keeps its
  whole parent alive**: `:binary.copy/1` a small slice before storing it long-term (e.g. a 32-byte key out of a 1 MB
  packet).
- Use `byte_size/1`, never `String.length/1`, for binary data.
- Integer fields: `<<x::little-signed-32>>`, `<<x::little-signed-64>>`, `<<x::little-unsigned-32>>`. Generate them,
  don't hand-write each.
- Comprehensions over binaries: `for <<x::little-32 <- bin>>, into: ...`. Avoid `:binary.bin_to_list` + `Enum`.

## 3. TL codegen

- All encode/decode code is **generated at compile time** from the `.tl` schema. No runtime schema interpretation and no
  runtime map lookup by constructor ID.
- Decode: one multi-clause function matching `<<id::little-unsigned-32, rest::binary>>`, one clause per constructor.
- Encode: one function per type returning iodata; optional fields driven by a precomputed `flags` integer.
- TL `bytes`/`string`: length < 254 is 1 length byte, otherwise `0xFE` + 3-byte little-endian length; pad to a
  multiple of 4. `gzip_packed` uses `:zlib.gunzip/1`.
- Compile time is a budget (there are thousands of constructors): split the generated code into a sensible number of
  modules, and measure `mix compile --force` when changing the generator.

## 4. Crypto

- OTP 29 has **no AES-IGE cipher**. It's the most-called crypto path, so benchmark any change to it.
  - **Encryption is one AES-256-CBC call:** CBC over `x(i) xor x(i-2)` with IV `y(0)`, then XOR with
    `x(i-1)`; the derivation is in `Telixir.MTProto.Crypto.IGE`. Each call into `:crypto` has a fixed cost, and
    the block-by-block loop made about 200 of them per KiB. The CBC form is 5x faster at 1 KiB and 8x at
    64 KiB, with far less heap garbage, and +47-52% on 512 KiB uploads end to end
    (`bench/crypto_paths.exs`, `bench/e2e_load.exs`).
  - **Decryption has no such shortcut,** because each block's input depends on the plaintext just
    decrypted. The rules below apply to it. Create the key schedule once per message with
    `:crypto.crypto_init(:aes_256_ecb, key, false)`, feed 16-byte blocks through `:crypto.crypto_update/2`,
    and never call `crypto_one_time` per block. XOR with `:crypto.exor/2`.
  Measured on 64 KB: binary match + one `crypto_init` 1.19 ms; per-block `crypto_one_time` 3.35 ms (2.8x slower);
  splitting into a vector of blocks first 1.46 ms (1.23x slower, 1.35x memory). Collect the output blocks with
  binary append (`<<acc::binary, block::binary>>`): 1.07 ms / 608 KB, against 1.22 ms / 672 KB for an iodata
  accumulator, and no improper lists for Dialyzer to flag (`Telixir.MTProto.Crypto.IGE`, `bench/mtproto_crypto.exs`).
  Keep `:crypto.exor/2` for the XORs: doing them on 128-bit integers with `bxor` (one fewer `:crypto` call per
  block) was 9% slower, because those are big-integer operations.
- **Per-message `:crypto` calls:** 3 hashes and 1 `crypto_init` each way, which is the
  minimum (the AES key changes with every message). Creating a context or making one-shot
  hash calls tops out at ~4–7 M/s across the node, inside OpenSSL; a cached `hash_init` state
  is slower still. `strong_rand_bytes` gets slower as more processes call it, so padding
  comes from `Telixir.MTProto.Crypto.Padding`. On Windows the real limit is binary allocator
  carriers (no `mseg_alloc`): every off-heap binary made per message counts, and
  `+MBmmbcs 1024` removes the churn (`bench/crypto_contention.exs`).
- Compare secrets (`msg_key`, auth key hashes, SRP proofs) with `:crypto.hash_equals/2` (constant time), never `==`
  or a pattern match.
- Validate decrypted messages before trusting them: `msg_key` recomputed and equal, `session_id` matches, the
  length field is a multiple of 4, and 12–1024 bytes of padding remain.
- Hashes: `:crypto.hash/2`, or `hash_init`/`hash_update` with iodata. Big numbers (DH, SRP): `:crypto.mod_pow/3` and
  `:binary.encode_unsigned` / `:binary.decode_unsigned`.
- Random: `:crypto.strong_rand_bytes/1` only.

## 5. Processes and messages

- Message passing **copies terms** (except refc binaries). Cross process boundaries with binaries, not large decoded
  structs. Preferred shape: the session process frames, decrypts and routes the **raw result binary** to the waiting
  caller, which decodes it. That spreads decode CPU across callers instead of serialising it in the session.
- Use `:gen_statem` for protocol state (handshake, connected, reconnecting). Reply to callers asynchronously with
  `GenServer.reply/2` / `:gen_statem.reply/2` when the `rpc_result` arrives; never block the session.
- High-traffic processes (session, updates): `Process.flag(:message_queue_data, :off_heap)`.
- Idle accounts: hibernate after inactivity (`{:hibernate, ...}` / `:hibernate_after` in `start_link` opts) to cut
  memory when thousands of accounts are connected.
  Measure with `bench/account_memory.exs`: an idle account is about 17 KB in the library, and a
  hibernation plus wake-up costs about 9 µs, so a process woken on a timer (the session's
  keepalive ping) can hibernate after 1 s. Anything a process keeps in its dictionary or state
  stays for its whole idle life: a 4 KiB padding buffer per session was a sixth of an account.
- Sockets: `:gen_tcp` with `[:binary, packet: :raw, active: :once, nodelay: true]` (or `{:active, n}`). MTProto
  transports use little-endian length prefixes, so `packet: 4` (big-endian) doesn't apply; frame by hand with a
  buffered pattern-matching parser.
- No `GenServer.call` chains on hot paths. Shared read state goes in ETS, not behind a process.

## 6. General Elixir hygiene on hot paths

- Avoid: `++` in loops, `length/1` on long lists in guards, `Enum.at/2`, building intermediate lists with long
  `Enum` pipelines (use one `Enum.reduce/3`, a comprehension, or tail recursion), exceptions for control
  flow. Logger macros only evaluate their arguments when the level is enabled, and `:debug` calls can be
  purged at compile time (`compile_time_purge_matching`), so per-packet debug logs cost nothing in prod.
- Prefer structs with `%{s | field: v}` updates; enforce keys with `@enforce_keys` where it's cheap.
- Telemetry (`:telemetry`, pure Erlang) only at boundaries (request start/stop, reconnect, flood wait), never per block.

## 7. Proving it

- Every hot-path change ships with a **Benchee** script in `bench/` (`time`, `memory_time`, `reduction_time`) and
  before/after numbers in the pull request. A regression > 5% needs a written reason.
- Profile with `:tprof` (OTP 27+) before optimising; optimise what the profile shows, not what looks slow.
- Correctness first: a faster version must pass the same byte-exact vectors and property tests.
