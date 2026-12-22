# Messages, files and history

Everything here works for user and bot accounts alike, except where Telegram itself allows only
one of them. `:agent_42` is the client's `:name`; see [Accounts and storage](accounts-and-storage.md) to start
one.

## Send a message

```elixir
{:ok, message} = Telixir.send_message(:agent_42, "@ana", "Lunch at 13:00?")
{:ok, _reply} = Telixir.reply(message, "Confirmed", silent: true)
{:ok, %Telixir.Chat{type: :channel, title: title}} = Telixir.get_chat(:agent_42, "t.me/some_channel")
```

A peer can be `"me"`, `"@username"`, a `t.me` link, `"+phone"`, an id, or a `Telixir.User`,
`Telixir.Chat` or `Telixir.Message` (see `Telixir.Peer`). Ids are Bot API style, the same as mtcute, Telethon
and Pyrogram use: `-100...` for channels and supergroups.

Every user and chat the client sees (in updates and in answers) goes into a peer cache, which
the storage saves next to the session. So a username is asked from Telegram once, and an id
works after a restart. An id the client never saw can't be used: Telegram needs the access
hash that comes with it. Name it by username or phone the first time.

A message carries one random id across retries, so a retry never sends it twice.

## Files, buttons and edits

```elixir
{:ok, _photo} = Telixir.send_photo(:agent_42, "@ana", "photos/menu.jpg", caption: "The menu")
{:ok, _file} = Telixir.send_document(:agent_42, "@ana", "documents/plan.pdf")
{:ok, _album} = Telixir.send_album(:agent_42, "@ana", Path.wildcard("trip/*.jpg"), caption: "The trip")

# Received photos and documents, from whichever DC stores them:
{:ok, path} = Telixir.download(message_with_photo, to: "downloads/photo.jpg")
{:ok, bytes} = Telixir.download(message_with_document)

# A bot's buttons are typed (Telixir.Button), by row; press one by its label:
{:ok, %Telixir.CallbackAnswer{}} = Telixir.click(message_from_bot, "Show more")

{:ok, _edited} = Telixir.edit_message(message, "Lunch moved to 13:30")
{:ok, 2} = Telixir.delete_messages(:agent_42, "@ana", [message, 1234])
```

- A file is a path (streamed from disk in 512 KB parts, 4 at a time) or
  `{:binary, data, file_name}`. `progress:` reports the bytes sent.
- Received media is typed too: `Telixir.Message.media` is a `Telixir.Photo` or `Telixir.Document`, and the
  messages of one album share an `album_id`.
- Downloads come in 512 KB parts, 4 at a time, to a file, to memory, or as a lazy stream
  (`to: :stream`). A file on another DC gets its own session there, with the account's login
  carried over. An expired file reference is renewed by fetching the message again.
- Pressing a callback button asks the bot, and returns what it answered. Its next messages
  arrive as updates: in a `Telixir.conversation/4`, `get_response/2` waits for them.

## Forward, pin, react, mark as read, show typing

```elixir
{:ok, [copy]} = Telixir.forward_messages(:agent_42, "@bob", [message])
{:ok, copies} = Telixir.forward_messages(:agent_42, "@bob", [120, 121], from: "@ana", drop_author: true)

:ok = Telixir.pin_message(message, silent: true)
:ok = Telixir.unpin_message(message)
:ok = Telixir.react(message, "👍")
:ok = Telixir.mark_read(:agent_42, "@ana")

# "typing…" while the answer is prepared, cancelled when it's ready (or if it raises):
{:ok, answer} = Telixir.typing(:agent_42, "@ana", fn -> Reports.render(query) end)
```

- A forward returns the new messages, in order, with `nil` for one Telegram skipped (a
  deleted message); `forwarded_from` on a message says where it first came from. Like a send,
  each message carries one random id across retries.
- A message's `reactions` and `pinned?` come with it; `Telixir.react(message, nil)` takes this
  account's reactions off.
- Reading moves the account's update sequence: the client applies Telegram's answer, so it
  doesn't fetch what it already knows.

## Format a message

```elixir
import Telixir.Text, only: :sigils

Telixir.send_message(:agent_42, lead, ~m"Hi **#{lead_name}**, the meeting is at #{time}")
Telixir.send_message(:agent_42, lead, ~h|<b>Found</b> #{count} results, <a href="#{url}">see them</a>|)
Telixir.send_message(:agent_42, lead, Telixir.Text.concat(["Hi ", Telixir.Text.bold(lead_name)]))
Telixir.send_message(:agent_42, lead, template, parse_mode: :markdown)
```

- A plain string is always sent as plain text: a name like `snake_case_fan` stays as typed.
- The `~m` (Markdown) and `~h` (HTML) sigils parse their markup when your code compiles: a
  mistake is a compile error. Interpolated values go in as plain text, never parsed, so text
  from users is safe in them.
- `parse_mode:` parses a string at run time (templates from a database). Bad markup returns
  `{:error, %Telixir.Error{type: :invalid_markup}}`; nothing is dropped silently.
- `Telixir.Text.to_markdown/1` and `to_html/1` turn a received message back into markup, escaped
  (safe to show in a page).

Markdown is the syntax mtcute and Pyrogram share (`**bold**`, `__italic__`, `--underline--`,
`~~strike~~`, `||spoiler||`, `` `code` ``, ```` ``` ```` blocks, `[text](url)`, `> quote`);
HTML is Telegram's tag set. Entities are `Telixir.Entity` structs, with offsets counted in UTF-16
as Telegram does; `Telixir.Entity.text/2` gives the text one covers.

## Read history and the chat list

```elixir
# Newest first, as a lazy stream: pages of 100 are asked as it's read.
Telixir.stream_messages(:agent_42, "@ana", limit: 50) |> Enum.filter(& &1.outgoing?)
Telixir.stream_messages(:agent_42, "t.me/some_channel", search: "release") |> Enum.take(10)

# By id, in the order asked; nil where there's none.
{:ok, [first, nil]} = Telixir.get_messages(:agent_42, "@ana", [120, 121])

# Your chats, most recent first, each once, with its latest message.
Telixir.stream_dialogs(:agent_42) |> Stream.filter(&(&1.unread_count > 0)) |> Enum.take(20)
```

## Wait for an answer

```elixir
{:ok, answer} =
  Telixir.conversation(:lead_client, "@agent_42", fn conv ->
    Telixir.Conversation.send_message!(conv, "Is the room free on Friday?")
    Telixir.Conversation.get_response!(conv).text
  end)
```

A conversation listens from the moment it opens, so a reply that arrives early isn't missed;
each message comes once, in order. Waits time out (30 s by default), and the conversation
ends with its function or its caller. While it's open, the client's handlers don't also get
the other side's messages (`handlers: :also` changes that). It's meant for scripts, tests and
one-off flows: a dialogue with a person that lasts belongs in a handler's per-chat state and
your database. See `Telixir.Conversation` for replies, edits and read receipts.

## Make a raw request

Anything without a function yet is a `Telixir.invoke/3` away. `Telixir.input_peer/3` gives the
`InputPeer` for any form of peer:

```elixir
{:ok, %Telixir.User{first_name: name}} = Telixir.me(:agent_42)
{:ok, %{_: :config}} = Telixir.invoke(:agent_42, %{_: :"help.getConfig"})

{:ok, peer} = Telixir.input_peer(:agent_42, "@ana")
{:ok, settings} = Telixir.invoke(:agent_42, %{_: :"messages.getPeerSettings", peer: peer})
```

A request is checked against the schema before it's sent: a misspelled field (`limt:`), a
missing one, or a `Telixir.User` where an `InputPeer` belongs raises `ArgumentError` saying which,
with "did you mean :limit?" when there's a close match.

Short `FLOOD_WAIT`s (up to `:flood_sleep_threshold`, 60 s by default) are slept through
within the call's `:timeout`. Every function returns `{:ok, value}` or
`{:error, %Telixir.Error{}}`, and errors are data you can match on:

```elixir
case Telixir.invoke(:agent_42, request) do
  {:ok, result} -> result
  {:error, %Telixir.Error{type: :flood_wait, value: seconds}} -> retry_in(seconds)
  {:error, %Telixir.Error{type: :rpc_error, message: message}} -> log(message)
end
```

## Receive raw updates

```elixir
:ok = Telixir.subscribe(:agent_42)

receive do
  {:telixir_update, :agent_42, %{_: :updateNewMessage, message: message}, %{users: users}} ->
    handle(message, users)
end
```

Updates arrive in order, and the users and chats they mention come with them. Subscribe
before the client starts (for example from a process started earlier in the same
supervisor) to also get what the client catches up on at start-up.

Each update arrives once while the client runs, and after a normal stop and restart. Where
it stands is saved every few seconds, though, so if the client crashes or the node dies
abruptly (killed, power loss), the last few seconds of updates come again after the
restart. If acting twice would matter (sending a reply, say), remember what you handled by
chat and message id.

Updates are sent to your process as messages and the client doesn't wait for you, so a slow
subscriber never slows the client. Keep the subscriber quick, though: its mailbox grows while
it's busy, and what's in it is lost if it crashes. Hand slow work (emails, big database
writes) to a task or a job queue. `Telixir.Handler` does that bookkeeping for you.
