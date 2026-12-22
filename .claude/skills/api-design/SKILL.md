---
name: api-design
description: Rules for the library's public, user-facing API (the Telixir facade, high-level methods, rich types, login flow, update handlers, conversations, files, errors, telixir_test helpers). Load before designing, writing, reviewing or documenting anything a library user calls, and when deciding how a feature should look to users.
---

# Public API design rules

Goal: **easier to use than mtcute, Telethon and Pyrogram**, by taking the best idea from each and expressing it the
Elixir way (pattern matching, supervision, streams), not by copying their syntax.

## 1. Best ideas to borrow

| From | Idea | Our form |
|---|---|---|
| Telethon | `client(Request)` raw calls next to friendly methods | `Telixir.invoke(client, %Telixir.TL.Messages.GetHistory{...})` |
| Telethon | Accept any peer form, resolve and cache access hashes | `peer` = `"@user"`, `"me"`, `"+phone"`, integer ID, `%Telixir.User{}`, `%Telixir.Chat{}`, `%Telixir.Message{}` |
| Telethon | `iter_messages` lazy pagination | `Telixir.stream_messages/3` returns a `Stream` |
| Telethon | `flood_sleep_threshold` | short `FLOOD_WAIT`s are slept automatically (default ≤ 60 s, configurable); longer ones return an error |
| Telethon | `conversation()` | `Telixir.conversation(client, peer, fn conv -> ... end)`; also the basis of `telixir_test` |
| Pyrogram | Bot-API-like rich types, `message.reply()` | `%Telixir.Message{}` carries its client, so `Telixir.reply(msg, "text")` works |
| Pyrogram | Composable filters | pattern matching in handler clauses first; `Telixir.Filter` helpers only for what patterns can't express |
| mtcute | Login with callbacks: `run({phone, code: () => ...})` | `Telixir.login(client, phone: ..., code: fn -> ... end, password: fn -> ... end)` |
| mtcute | Step-wise login for UIs | `Telixir.Auth` returns `{:code_required, step}` / `{:password_required, step}` / `{:ok, user}`, driveable from LiveView |
| mtcute | Pluggable storage, dispatcher, conversation state (FSM/scenes) | `Telixir.Storage` behaviour (ETS, Ecto); `use Telixir.Handler`; per-chat state in handlers |
| all three | Session export/import string | `Telixir.Session.export/1` / `import/1` (marked secret) |

## 2. Shape of the API

- **Supervision-friendly**: `{Telixir, name: MyApp.Agent42, api_id: ..., api_hash: ..., storage: {Telixir.Storage.Ecto, repo: MyApp.Repo}}`
  goes in a supervision tree; a `name` or pid is the `client` argument everywhere. Multi-account = start more children.
- **Argument order**: `client` first, then the required subject (`peer`, `message`, `file`), then a keyword list `opts`
  last. Same name means same meaning everywhere (`limit`, `offset_id`, `reply_to`, `parse_mode`, `silent`, `schedule`).
- **Return values**: `{:ok, value} | {:error, %Telixir.Error{}}`; `!` variants raise `Telixir.Error`. Streams raise inside
  enumeration (documented). Errors are always `%Telixir.Error{}`, never bare atoms (storage behaviour callbacks
  excepted).
- **Agreed conventions**:
  - A function that acts on one existing message takes a `%Telixir.Message{}` first (it carries its client). A
    message known only by chat and id comes from `Telixir.message/4`; never add `{peer, id}` overloads.
  - Every function of `Telixir`, `Telixir.Conversation` and `Telixir.Session` returning `{:ok, _}`/`:ok` or an error has a
    `!` variant. The step-wise `Telixir.Auth` functions don't: their errors are normal UI states.
  - Every function that makes a request takes `opts` last with `:timeout` (ms, default 30 s, for the whole
    call when it makes several requests), validated with `Keyword.validate!/2` so unknown options raise.
  - `telixir_test` helpers behave the same live and on `Telixir.Test.Fake`: one meaning for a text pattern
    (`Telixir.Test.Match`) and the same options, checked in both modes.
- **Errors are data**: `%Telixir.Error{type: :flood_wait, value: 30, code: 420, message: "FLOOD_WAIT_30"}`. Known RPC errors
  map to atoms (generated); unknown ones keep the original string.
- **Options** are validated (NimbleOptions is acceptable here: pure Elixir and not on a hot path), and their docs are
  generated from the schema.
- **Naming**: idiomatic snake_case verbs (`send_message`, `edit_message`, `delete_messages`, `get_chat`,
  `stream_dialogs`, `download_media`). Raw TL names stay under `TL.*`.
- **Don't leak internals**: high-level functions return `Telixir.*` types, never TL structs; each rich type keeps the
  original under a `raw` field for power users.

## 3. Feature checklist (each high-level feature should cover)

- Formatting: `parse_mode: :markdown | :html | nil`; `Telixir.Format` helpers build entities safely.
- Files: input may be a path, binary, `{:binary, data, filename}` or `Enumerable` stream; chunked parallel upload,
  `progress: fn sent, total -> ... end`; download `to: path | :binary | :stream`.
- Updates: `use Telixir.Handler` with `handle_message/2`, `handle_callback/2`, `handle_edit/2`, etc., matched by pattern:
  ```elixir
  def handle_message(%Telixir.Message{text: "/offer " <> query} = msg, state) do
    Telixir.reply(msg, Offers.render(query))
  end
  ```
- Conversations: `Telixir.Conversation.send/3`, `get_response/2` (with timeout), `get_edit/2`, `click/3` for inline buttons.
- Telemetry: documented `[:telixir, ...]` events for requests, flood waits, reconnects, updates gaps.

## 4. Documentation and examples

- Every public function: `@doc` with a runnable example, `@spec`, options table. Doctests where they don't need a
  network.
- Guides: Getting started, Login (callback and step-wise/LiveView), Handlers, Files, Multi-account, Testing with
  `telixir_test`, Migrating from Telethon/Pyrogram/mtcute (side-by-side snippets).
- Before adding an API, write the usage example first. If it's longer than the Telethon/Pyrogram/mtcute equivalent,
  redesign it.

## 5. Boundary with the core

The API layer may be convenient but must not slow the core: no extra process hops on the request path, peer
resolution reads ETS directly, and convenience conversions (TL → `Telixir.*` types) happen in the caller's process.
Hot-path concerns belong to the `core-performance` skill.
