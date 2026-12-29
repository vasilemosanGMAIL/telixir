# Changelog

All notable changes to the four apps (`telixir_tl`, `telixir_mtproto`, `telixir`, `telixir_test`) are listed
here. They're released together, under one version.

## Versioning

- [Semantic Versioning](https://semver.org). Before 1.0, a minor version (0.2.0) may change
  the public API, and every such change is listed under **Breaking** with what to do instead.
  Patch versions (0.1.1) only fix bugs.
- The public API is the `Telixir` facade and the `Telixir.*`, `Telixir.Test.*` and `Telixir.TL.*` modules. The
  `Telixir.Client.*` and `Telixir.MTProto.*` modules are internal and can change in any release.
- A new Telegram API layer (`Telixir.TL.Api.layer/0`) is at least a minor version: Telegram renames
  and changes fields between layers, and raw `Telixir.invoke/3` requests follow them.
- The `[:telixir, ...]` and `[:telixir_test, ...]` telemetry events (`Telixir.Telemetry`,
  `Telixir.Test.Telemetry`) are public API: a removed event or metadata key is breaking; a new one
  isn't.

## 0.3.4 — 2026-12-29

### Added

- **Albums in `Telixir.Test.Fake`**: `deliver_album/4` sends 2 to 10 photos or documents as Telegram
  does, each its own message, with one `album_id`.
- **The test can choose what arrives first on a fake**: with `hold: true`, `Telixir.Test.Fake.deliver/4`
  and `deliver_album/4` keep the messages until `Telixir.Test.Fake.release/2`. So a race, such as an
  album's photo without text arriving before the one with the caption, is the same test every time.
  Without `:hold`, messages arrive at once, as before.
- **Checks for message sequences and unwanted replies in `Telixir.Test.Assertions`**: `assert_replies/3`
  waits for several replies in order, with others between, and `refute_reply/3` takes a pattern:
  "after the confirmation, no rejection". Both record everything that came in the transcript.
  `Telixir.Test.Fake.refute_sent/4` takes a pattern too.
- **One live run at a time per session.** A second run with the same session file, or a
  `mix telixir.login` during a run, stops at once and says which process has it. Before, the two
  read each other's replies. A run that was killed doesn't leave the session locked,
  unless it ran in a container that shares the session's folder: the error names the file to delete.

### Changed

- **Several files sent on a fake are one album**, as they are live: `send_photos!/3` and `send_files!/3`
  still deliver each as its own message, in order, but now with a shared `album_id`. Like live, they
  refuse an empty list and more than 10 files.
- **A pattern that isn't a string, a regex or a function raises `ArgumentError`** before the assertion
  waits for a message.
- **`telixir_test`'s errors leave the Mix environment to you.** The login command they give no longer
  starts with the running environment (`MIX_ENV=dev`): log in from dev, test, uat or any other that
  has the package and the account's config. The README shows how to name it once, with Mix's
  `preferred_envs`.

## 0.3.3 — 2026-12-28

### Added

- **A telemetry event for pacing in `telixir_test`**: `[:telixir_test, :pace, :stop]`, with the time a
  helper waited for its turn to send. With the request and flood wait events there were, it shows
  where a live suite's time goes. See `Telixir.Test.Telemetry`.
- **A time profile at the end of a live run**: add the formatter `Telixir.Test.TimeProfile` to ExUnit's
  to see how much went to pacing, flood waits, requests, and the bot and the tests themselves, and
  which tests were the slowest. It's in color in a terminal.
- **`Telixir.Test.Case` can check that the bot is up before the first test**:
  `ready: {"/help", ~r/Commands/, timeout: 60_000}`. A bot that doesn't answer costs one wait per run,
  not one per test, and the failure says so.

### Changed

- **`Telixir.Test.Case` asks Telegram whether the account is still logged in**, once per module. Before,
  it only read the saved session, so one ended from another device showed up as some other error.
  Now the error says the session ended and how to log in again.

### Fixed

- **`telixir_test`'s errors give a login command that works in your environment.** They always said
  `MIX_ENV=test mix telixir.login ...`, which fails when the package is only in `:dev`. Now they name
  the environment that's running.

## 0.3.2 — 2026-12-24

### Security

- **A forged answer during the key exchange can't crash the connection any more.** Before a key exists
  nothing is authenticated, so anyone on the network path could send an encrypted answer too short to
  hold its hash. It crashed the connection's process, and enough of them in a row the account's
  supervisor. Now it's refused, like any other bad answer. No key or message was exposed.
- **Compressed data that unpacks to itself is refused.** Decoding it would never have ended. Only
  Telegram's own servers could have sent it.
- **A CDN can't cut short a file whose size isn't known** (some photo sizes). Its parts were checked
  against Telegram's hashes, but not that the last one was there; now that one comes from the file's own
  DC.
- **`Telixir.Text.to_markdown/1` writes a code block's language only if it's one word.** Another user's
  message could name one that ended the block and added links or formatting to the Markdown.
- `Telixir.add_contacts/2` no longer quotes a bad contact in its error: it could hold a phone number.

### Changed

- **Less CPU for accounts with many updates or many peers.** Picking the users and chats each update
  of a batch names takes 30 to 40% less time. Opening a saved cache of 10,000 peers or more takes
  about 30% less; `Telixir.Storage.File` does that on every save of changed peers.

## 0.3.1 — 2026-12-23

### Fixed

- **`telixir_test` works with `eqrcode` 0.3 too.** It took only 0.2, which gives two warnings when it's
  compiled on Elixir 1.20, and a project that asked for 0.3 couldn't install both. `eqrcode` is
  optional: it draws the QR code of `mix telixir.login`. *What to do:* to lose the warnings, ask for
  `{:eqrcode, "~> 0.3.0"}`.
- The README says which of the four packages to add.

## 0.3.0 — 2026-12-23

The first version published on Hex. The versions below it were development versions, never
published; their notes are kept as a record of what the library does and why.

### Breaking

- **Telemetry events start with `:telixir` instead of `:tg`**: `[:tg, :request, :stop]` is now
  `[:telixir, :request, :stop]`. Measurements and metadata are the same. *What to do:* rename the
  events in your handlers and metrics; a handler left on an old name is never called. See
  [Upgrading](guides/upgrading.md#telemetry-events).
- **Process messages start with `:telixir_` instead of `:tg_`**: `Telixir.subscribe/1` sends
  `{:telixir_update, name, update, entities}`, and `Telixir.Auth.start_qr_login/2` sends
  `{:telixir_login, login, event}`. *What to do:* rename them in your `receive` and `handle_info/2`
  clauses; a catch-all clause would drop the new ones silently. See
  [Upgrading](guides/upgrading.md#process-messages).

### Changed

- The README is an introduction, and its details moved to guides: messages, bots, Phoenix and
  testing.
- Elixir 1.18 on OTP 27 is enough; 0.2.0 needed Elixir 1.20.
- A new guide, [What is supported](guides/protocol-support.md), lists what is implemented, what was
  tested only offline, and what is missing.
- `bench/RESULTS.md` sums up the benchmarks. The raw output is no longer in the repository.

### Fixed

- **An answer the server only announces is no longer lost.** For a large answer, the server may
  send `msg_detailed_info` instead of the answer. The session acked it as received even when it
  wasn't, so the caller waited until its timeout. Now it asks for the answer, up to 3 times, and
  acks it once it comes.
- **The session answers the server's questions about messages.** `msgs_state_req` gets their state.
  `msg_resend_req` gets the requests again under the same message ids, so the server can't run one
  twice.
- An update sent again inside another container is delivered once.
- **Updates that come during a login are no longer lost or late.** Until `updates.getState` was
  answered, the client dropped them. If the answer already counted one, it never came back;
  otherwise it came with the next update, or after 15 minutes. Now they're held, and each is
  delivered once, in order. A login with nothing new makes no extra request.
- **A login whose first `updates.getState` fails still gets updates.** The request was never tried
  again, so the client delivered none until it restarted. Now it's tried again, with a backoff.
- **A running client keeps Telegram's addresses up to date.** It read `help.getConfig` once, at the
  start. Now it reads it again when it expires and after `updateConfig` or `updateDcOptions`, at
  random moments so many accounts don't ask at once, and less often while it fails. New addresses
  go to the running connections as alternatives; a connection that works isn't dropped for them.
- IPv6 addresses are tried first when Telegram asks for it (`force_try_ipv6`).
- Documentation: "View source" leads to the right file for every package; `mix telixir.login` is shown
  with the `MIX_ENV=test` it needs; install examples use `~> 0.3.0`, which doesn't take 0.4; the Ecto
  storage recipe has its schemas and migration; and the Phoenix guide uses `current_scope`.

## 0.2.0 — 2026-12-22

A development version, and the first under the Telixir name. Not published on Hex.

### Breaking

- **Packages and modules are renamed.** `tg_client`, `tg_test`, `mtproto` and `tl` are now
  `telixir`, `telixir_test`, `telixir_mtproto` and `telixir_tl`; `TG`, `TgTest`, `MTProto` and
  `TL` are now `Telixir`, `Telixir.Test`, `Telixir.MTProto` and `Telixir.TL`. There are no
  aliases for the old names. *What to do:* update dependencies, module references and
  `config :telixir_test`, following the
  [migration guide](guides/upgrading.md#new-names).
- **The login task is `mix telixir.login`**, and tests get their client as `telixir_client` in
  the ExUnit context instead of `tg_client`. *What to do:* rename both where you use them.
- **Older releases can't read a session that 0.2.0 has saved.** 0.2.0 reads the old ones, so
  no new login is needed. *What to do:* back up the session files before upgrading; see
  [Upgrading](guides/upgrading.md#sessions-and-rolling-back).
- **`Telixir.Test.Fake` refuses an edit of a message the client didn't send**, or one sent to
  another chat, as Telegram does. *What to do:* fix the code or test that relied on it.

Unchanged: `TG_API_ID`, `TG_API_HASH`, `TG_SESSION_KEY`, the session file paths (`~/.tg_test`
included), the `[:tg, ...]` telemetry events and the `{:tg, ...}` and `{:tg_update, ...}`
process messages.

### Added in `telixir_test`

- `Telixir.Test.Actions.edit!/3` edits a sent message, paced and recorded like the other
  actions. The send helpers register their messages; for one sent directly, call
  `Telixir.Test.Chat.track/2` first.
- `Telixir.Test.Fake.edit/4` delivers a user's edit to the bot's `handle_edit/2`, with the same
  formatting options as the live client.
- `Telixir.Test.Case.on_exit_chat/2` cleans up a live test in a fresh conversation, even after
  the test process has exited.
- `Telixir.Test.Chat.export_transcript/2` exports the transcript as JSON or a map, with field
  selection and text limits.
- `:redact`, per case or per chat, hides private text in transcripts, helper errors and
  exports. A redactor that fails leaves the text out instead of showing it.
- `:request_timeout` in `Telixir.Test.Case` and `Telixir.Test.Chat` applies to every request a
  test makes; a timeout given to one call wins. `Telixir.Test.Chat.request_options/2` gives the
  same options to direct calls.

### Changed

- Live pacing is shared across tests and modules, per account and chat, and is kept through
  idle periods. Different accounts and chats don't wait for each other.
- The four packages are licensed under Apache-2.0, with a `NOTICE`. The TDLib schemas in
  `telixir_tl` keep the Boost Software License 1.0. Earlier versions had no
  open-source license.
- The built-in DC addresses, used for imported Pyrogram sessions, come from TDLib's defaults.
  DC 1 and DC 5 have new addresses.

### Packaging and checks

- GitHub Actions runs `mix precommit`, then builds the packages in dev, test and prod,
  requires identical bytes, and installs them in a separate project.
- `tools/local_hex.exs` builds the Hex packages into a signed local registry. It checks
  packaging for a later public release; it isn't how the library is distributed.
- Sessions written by two earlier versions, with their own code, are test fixtures: files in
  both storage formats and a session string load and are saved in the current format.

## 0.1.0-dev.1 — 2026-12-18

A development version. Not published on Hex.

### Login fixes (`telixir_test`)

- Terminal QR codes use fixed RGB black and white so terminal theme palettes cannot
  introduce stripes into the quiet zone.
- `mix telixir.login` prompts for a new login after a saved session is revoked or expires.
  Other account-check failures are formatted as readable errors rather than passing a
  `Telixir.Error` struct to `Mix.raise`. Regression tests cover phone and QR recovery.

### Validation and tooling

- Same-account resilience soak: 120 cycles with 64 accounts and 128 callers, including
  more than 88 uninterrupted minutes after preventing host sleep. Healthy load, silent
  timeouts, reconnects and RPC 500 retries passed; queues drained and resource counts
  stayed constant (`bench/e2e_soak.exs`).
- Separate probes verify that pending requests fail on a killed session, unaffected
  accounts continue, replacement processes recover and handler callbacks continue after
  injected exceptions (`bench/resilience_faults.exs`).
- Production Telegram live suite: 15 tests passed on 2026-12-18, including Saved Messages, BotFather and downloading from another DC.
  This is separate from the synthetic soak and does not validate a real CDN or proxy.
- Update the audit tool's transitive `yaml_elixir` dependency to 2.13.1, fixing
  EEF-CVE-2026-140436 without changing runtime dependencies.

Everything below is included in this first development version.

### Protocol (`telixir_tl`, `telixir_mtproto`)

- TL schema parser and compile-time codecs for API layer 232 (TDLib's schema), checked
  against Telethon's serialisation byte for byte, with property tests for every combinator.
- Decoded strings don't keep their packet alive: a `string`/`bytes` longer than 64 bytes
  that is less than half of the binary it came from is copied out of it, so keeping a message
  text (or a `raw` map) no longer keeps its whole page of results in memory. File parts stay
  slices, with no copy. About 80 to 125 ns per copied string, 1 to 2% of decoding a page of
  100 messages (`bench/tl_retention.exs`).
- Fast large objects: the constructors that would pass 32 keys (`message`, `user`,
  `channel`, `userFull`, `channelFull`, `config`, `starsTransaction`) keep their flag-only
  fields as a list under `:flags` (`user.flags == [:contact, :bot]`), read with
  `Telixir.TL.flag?/2`. `user` and `channel` become flat maps; the four still past 32 keys are built
  from a constant template with only their present fields merged in. A page of 100 messages
  with their users decodes 4.5 times faster in half the memory; `user` 4 to 6 times faster
  (`bench/tl_large_maps.exs`).
- A grouped constructor's `:flags` list visits only the set bits of each flag word, and a
  decoded string matches its padding in the same pattern: `user` 31 to 53% faster, `channel`
  25 to 42%, a page of 100 messages with their users 18%
  (`bench/tl_large_maps.exs`).
- `gzip_packed` answers are inflated with one zlib stream per process, reset after each
  payload, instead of a new stream each time: inflating a page of history takes about 12 µs
  every time, where a new stream took 37 to 40 µs about half of the time (decoding a
  compressed page: median -12%). About 40 KB of native memory per process that inflates
  (`bench/tl_gunzip.exs`).
- MTProto 2.0: auth key creation (PQ, RSA, DH), the encrypted session as a `:gen_statem`,
  reconnects with backoff (trying each of a DC's addresses in turn), keepalive, salts, clock
  correction, acks, resends, and the security checks (message key, session id, padding,
  replay window, DH and SRP parameters).
- Future salts: a keepalive interval after connecting, the session asks for the next 32
  server salts (`get_future_salts`) and switches to each when it starts
  (`Telixir.MTProto.Session.Salts`). The hourly salt change no longer costs a `bad_server_salt` and
  a resend of the requests in flight. A `bad_server_salt` asks for the salts again. `Telixir`
  takes `:keepalive`, the interval of keepalive pings (1 to 70 s, default 60 s).
- Requests that reach a session together go out in one `msg_container`, with the waiting
  acks: one encryption and one send for the batch (+12% to +22% requests a second when
  several callers share a session, `bench/e2e_load.exs`).
- Transports: intermediate, padded intermediate and obfuscated (Obfuscated2), checked
  against Telethon byte for byte; SOCKS5 proxies (with a username and password) and MTProxies
  (plain and `dd` secrets).
- AES-IGE on `:crypto`, encryption as one AES-256-CBC call. Benchmarks in `bench/`.

### Client (`telixir`)

- Accounts as supervised processes (`{Telixir, name: ..., ...}`), with encrypted file storage
  (`Telixir.Storage.File`) or memory storage, and a saved peer cache (capped, 300,000 rows by
  default). `Telixir.Session.export/2` turns a logged-in account into an encrypted string, which
  `Telixir.Storage.String` starts a client from (for a secrets manager or an environment
  variable).
- Login by QR code or login code, with 2FA, and bot login by token (`Telixir.Auth`). With the
  `:bot_token` client option, a bot logs in by itself when it starts, retrying network and
  server errors. `Telixir.login/2` on a client logged in as another account returns
  `:account_mismatch`. Every login function that stops at 2FA returns
  `{:password_required, %{hint: hint}}`. `Telixir.Auth.start_qr_login/2` runs a QR login in the
  background and sends its steps as messages, for a LiveView.
- `Telixir.me/2` is fetched once and cached (`refresh: true` asks again).
- `Telixir.invoke/3` with flood-wait sleeping, server-error retries, DC moves and a schema check
  of every request (`Telixir.TL.Check`); `Telixir.input_peer/3`.
- An updates engine that delivers every update once, in order, and catches up after gaps
  and restarts; `Telixir.subscribe/1` and `Telixir.Handler` (per-chat order, parallel across chats;
  a callback changes its chat's state only by returning `{:state, new_state}`).
- Messages: send, reply, edit, delete, forward, pin, react, mark as read, typing; Markdown and
  HTML (`Telixir.Text`); photos, documents, videos, voice messages, audio and albums, from a
  path, a binary or a stream (`{:stream, enumerable, name, size}`), or sent again from a
  received message; contacts and locations (`Telixir.Contact`, `Telixir.Location`); downloads from any
  DC, and from Telegram's CDN DCs for files it serves there (decrypted, and checked against
  the file DC's SHA-256 hashes; a part the CDN can't give, or that fails its check, comes
  from the file's DC, with a `:cdn_fallback` retry event); pressing bot buttons.
- Fake-TLS MTProxies (`ee` secrets, in hex or base64 as links have them): the connection
  opens with a ClientHello shaped like current Chrome's (byte for byte mtcute's from the same
  random bytes), checks that the proxy's answer is signed with the secret, and goes on in TLS
  records (`Telixir.MTProto.Transport.FakeTls`). Each kind of file takes only its own options (a document has no
  `:spoiler`), and an album item takes its own (`{:document, file, file_name: "Plan.pdf"}`).
  A wrong option or album item raises `ArgumentError` before anything is uploaded, and a
  file already on Telegram goes again only as what it is (a photo as a photo).
- One API shape throughout: a function that acts on a message takes a `%Telixir.Message{}`, and
  `Telixir.message/4` gives one for a message known only by its chat and id (one an app stored),
  for any of them: edit, reply, pin, react, delete. Every function of `Telixir`,
  `Telixir.Conversation` and `Telixir.Session` that can fail has a `!` variant, every one that makes a
  request takes `:timeout` (the step-wise `Telixir.Auth` functions and `Telixir.log_out/2` included),
  and errors are always `%Telixir.Error{}` (`Telixir.Session.parse/2` too). `Telixir.Error` messages say
  what went wrong in words, with Telegram's error in brackets; `Telixir.Error.types/0` lists
  every type.
- History and chat list as lazy streams (`Telixir.stream_messages/3`, `Telixir.stream_dialogs/2`),
  messages by id (`Telixir.get_messages/4`).
- Conversations (`Telixir.conversation/4`).
- Groups and channels: members as a lazy stream, filtered (admins, bots, banned, restricted)
  and searched (`Telixir.stream_members/3`, `Telixir.get_member/4`, `Telixir.Member`); `Telixir.ban/4` (timed
  or forever), `Telixir.unban/4`, `Telixir.kick/4`, `Telixir.restrict/5` and `Telixir.promote/5` (rights and
  restrictions as atoms, checked against the layer); `Telixir.join_chat/3` by a public name or
  an invite link, `Telixir.leave_chat/3`, and `Telixir.create_invite_link/3` (`Telixir.Invite`). Basic
  groups work too, where Telegram lets them; what needs a supergroup returns
  `:supergroup_required`. Members joining, leaving, banned, restricted, promoted or demoted
  come typed to `handle_member/2` (`Telixir.MemberUpdate`, with `change: :joined | :left | ...`),
  in their chat's lane.
- Handlers: `handle_command/4` gets this bot's commands split into name and arguments
  (`/offer@my_bot 3 rooms` is `"offer"`, `"3 rooms"`); a command for another bot in the same
  group goes to `handle_message/2` like any message (`Telixir.Message.command/2`). A
  `:rate_limit` of `{count, ms}` per sender sends the rest of a flood to `handle_limited/2`,
  or skips it. A new guide, "Multi-step dialogs", shows a dialog as the chat's state, and is
  run as a test.
- Profiles: `Telixir.get_chat_info/3` reads a user's bio, a group's or channel's description and
  member counts, its pinned message and invite link, and a bot's description and commands
  (`Telixir.ChatInfo`). `Telixir.update_profile/2` and `Telixir.set_username/3` change the account's name,
  bio and username, and refresh `Telixir.me/2`. `Telixir.Test.Fake` answers them all.
- Contacts and search, for user accounts: `Telixir.get_contacts/2`, `Telixir.add_contacts/3` (by
  phone, `nil` for a number not on Telegram), `Telixir.delete_contacts/3`, `Telixir.block/3` and
  `Telixir.unblock/3`; `Telixir.search_chats/3` finds users, groups and channels by name, and
  `Telixir.search_messages/3` streams the messages that match a text in every chat.
  `Telixir.Test.Fake` answers them all for a user account, and refuses them to a bot as Telegram
  does.
- Moving from Telethon or Pyrogram: `Telixir.Session.from_string/2` reads their session strings
  (Telethon's `StringSession`, Pyrogram's current and two older formats), and
  `Telixir.Session.seal/2` turns the result into a `Telixir.Storage.String` session, so an account
  keeps working without logging in again. A string that isn't one is
  `{:error, %Telixir.Error{type: :invalid_session}}`.
- Bots: the command menu, `Telixir.set_commands/3`, `Telixir.get_commands/2` and
  `Telixir.delete_commands/2`, by scope (everyone, private chats, groups, group admins, one chat,
  its admins, one member) and language, checked as Telegram checks them before sending.
- Bots: inline buttons and reply keyboards on sends and edits (`:buttons`, `:keyboard`,
  `Telixir.Button`; an edit takes inline buttons only), button presses in `handle_callback/2`
  (`Telixir.Callback`), `Telixir.answer/3`, `Telixir.callback_message/2`, `Telixir.reply/3` to a press, and
  `Telixir.Message.command/1`.
- `:proxy` (SOCKS5 or MTProxy) and `:obfuscated` options, for networks that block Telegram.
- `:telemetry` events for requests, retries, dropped connections, update gaps and handler
  crashes (`Telixir.Telemetry`).

### Performance

- Message padding comes from a small `:crypto.strong_rand_bytes/1` buffer per process, and
  encryption hashes `msg_key` over one binary instead of copying the plaintext again. In
  parallel, the client side of one RPC runs 3× faster at 24 workers (118k → 356k/s). On
  Windows, the VM flag `+MBmmbcs 1024` raises that to 514k/s, and is now documented in the
  README (`bench/crypto_contention.exs`).
- An idle account keeps about 17 KB instead of 21 KB: the padding buffer is 256 bytes instead
  of 4 KiB, and the session hibernates a second after its last message instead of 15 s, so
  the keepalive ping each minute no longer leaves it at 12 KB for 15 s. New
  `bench/account_memory.exs` measures idle accounts (linear up to 3,000 tested) and idle chats
  (`bench/account_memory.exs`).
- Stream uploads copy each byte once: 51x faster with 4 KiB chunks, 4.8x with 64 KiB
  (`bench/stream_chunks.exs`).
- Checking whether a client has an open conversation, once per update batch, no longer
  scans every conversation on the node: 0.33 µs with 1,000 open elsewhere, against 33 µs.
- The periodic save of where updates left off skips the fsync (`Telixir.Storage`'s new optional
  `save_progress/2`; `Telixir.Storage.File` implements it).
- An account with no subscriber, handler or conversation doesn't trim updates' users and
  chats; `Telixir.me/2`'s cached user no longer makes every request copy it; `Telixir.Storage.String`
  no longer keeps a second, never-read copy of every peer; the peer cache doesn't rescan
  itself for each new peer while nearly all of it waits to be saved.

### Security hardening

- `inspect/1` of a `Telixir.ChatInfo` no longer shows its raw answer (the users' phone numbers)
  or its invite link, and a `Telixir.Invite` no longer shows its link: anyone who has one can join.
- An imported Telethon session reaches a known DC at Telegram's own address, not the one in
  the string, which someone else could have pointed at their server
  (`trust_address: true` keeps the string's, for a proxy or a local test server).
- `Telixir.Handler` takes `:max_chats`: past it, updates of new chats are skipped with one
  warning, so a bot anyone can message has a ceiling on its processes and queues.
- 2FA: the server's `B` and a new password's parameters get the key exchange's checks; an
  unknown password algorithm is an error, not a crash; a password that isn't a string raises
  without showing it.
- Session and peer files are written 0600 and synced before the rename, and bound to their
  file name, so one account's file copied over another's doesn't decrypt. Older files still
  load. Downloads' `.part` files are 0600 too.
- Session and peer files go through a new temporary file with a random name, created
  exclusively, so a file or link planted next to them is never followed; a failed write
  removes it. A volume without Unix modes (vfat, CIFS) no longer makes every save fail.
- A failed session save is logged (without the data) and the client keeps running, instead of
  crashing and restarting.
- The home DC's media session keeps the account's key on `-404`, like the main session: a
  forged `-404` no longer leaves uploads and home-DC downloads failing with
  `AUTH_KEY_UNREGISTERED`.
- The updates engine holds at most 10,000 updates, users and chats while a difference runs,
  and the key exchange refuses answers over 64 KiB.
- `telixir_test`: the "would this be committed?" check ignores git's environment variables and
  refuses on git errors; transcripts escape C1 controls, bidi characters, line and paragraph
  separators, noncharacters and invalid UTF-8.
- `Telixir.login!/2` and `Telixir.qr_login!/2` no longer put the 2FA hint in the exception's message
  (`login/2` returns it); `edit_message/2` and `react/2`'s argument errors name the message
  id, not the peer.
- A request field of the wrong type raises `ArgumentError` without the value, in its message,
  its stack trace or the telemetry event.
- A SOCKS5 proxy's handshake has one deadline in all, not one per reply.
- A SOCKS5 proxy that hangs up during the handshake is always `{:socks5, :closed}`, whether
  the socket reports it on a send or a receive, or as a reset or abort.
- A session for files on another DC makes at most one new auth key per 5 minutes on `-404`
  (`Telixir.MTProto.Session`'s new `:forget_interval`), so forged `-404`s can't make one each time.
- Handler log lines no longer show the chat's id, a person's Telegram id in a private chat,
  unless the handler has `crash_details: true`. The telemetry event still has it, documented
  as personal data.

### Testing (`telixir_test`)

- `Telixir.Test`: live end-to-end tests of bots from ExUnit, with `mix telixir.login`.
- `Telixir.Test.Fake`: an offline Telegram for testing handlers in CI, with users and groups,
  text, photos, documents, contacts and locations, inline and reply-keyboard button presses,
  pins, `messages.getMessages`, Telegram's usual refusals, and assertions on what the bot
  sent, edited, pinned and answered. A method it doesn't fake answers `METHOD_NOT_FAKED`.
  Supergroups (`supergroup/2`) number their messages and updates apart, as Telegram does;
  members join and leave (`join/4`, `leave/3`) as member updates, and `member/3` shows what
  a moderating bot did with `Telixir.ban/4`, `Telixir.restrict/5`, `Telixir.promote/5` and the rest.
  Like Telegram, it pushes updates only on a connection that asked for them, never on the
  client's media session, so a file sent just before a reply can't make the reply go missing.
- `use Telixir.Test.Case, fake: Bot` runs the same tests (`send!`, `assert_reply`, `click!`,
  `assert_answer`, ...) offline on `Telixir.Test.Fake` instead of a live account.
- A text pattern means the same in every assertion, live and on the fake (`Telixir.Test.Match`):
  a string is contained in the text, `""` matches a message without text, a regex matches,
  a function decides. Every helper refuses an unknown option, on the fake too, where an
  option the live call takes is checked even when the fake has no use for it.
