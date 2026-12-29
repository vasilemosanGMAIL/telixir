# Testing

`telixir_test` tests bots two ways: offline against a fake Telegram, for CI, and live against the
real one, by hand. Add it for tests only:

```elixir
{:telixir_test, "~> 0.3.0", only: :test}
```

The environment is your choice (`only: [:dev, :test, :uat]`, say). Its Mix task, `mix telixir.login`,
exists only in those. Name the one to log in from in your project's `mix.exs`, or set `MIX_ENV`, which
wins over it:

```elixir
def cli, do: [preferred_envs: ["telixir.login": :test]]
```

## Offline, with a fake Telegram

`Telixir.Test.Fake` (in `telixir_test`) is a Telegram on your machine: your handler modules run
unchanged against a real client, with no network and no account, so the tests run in CI:

```elixir
test "offers homes, then saves the type" do
  fake = Telixir.Test.Fake.start(handlers: [MyApp.ShopBot])

  Telixir.Test.Fake.deliver(fake, "@ana", "/offer 3 rooms")
  offer = Telixir.Test.Fake.assert_sent(fake, "@ana", ~r/3 rooms/)

  Telixir.Test.Fake.click(fake, offer, "House")
  Telixir.Test.Fake.assert_answered(fake, "Saved")
  Telixir.Test.Fake.assert_edited(fake, "@ana", "Type: house")
end
```

Each fake is its own account and server, so tests stay `async: true`. It fakes private chats
and groups (`Telixir.Test.Fake.group/2`, `deliver(fake, "@ana", text, chat: group)`), text, photos,
documents, contacts and locations, inline and reply-keyboard buttons (a "Share phone" button
sends a contact), edits, deletions, pins, `messages.getMessages`, and Telegram's usual
refusals (`MESSAGE_NOT_MODIFIED`, `QUERY_ID_INVALID`, ...). A method it doesn't fake answers
`METHOD_NOT_FAKED` and logs a warning naming it.

### Albums, and what arrives first

`deliver_album/4` sends several photos or documents with one `album_id`, each its own message. With
`hold: true`, they arrive when the test calls `release/2`, in the order it chooses. A race that a live
run shows now and then becomes a test that shows it every time:

```elixir
test "an album's text may come after its other photos" do
  fake = Telixir.Test.Fake.start(handlers: [MyApp.ShopBot])

  [with_text, plain] =
    Telixir.Test.Fake.deliver_album(fake, "@ana", [:photo, :photo],
      caption: "3 rooms, 500 EUR",
      hold: true
    )

  Telixir.Test.Fake.release(fake, plain)
  Telixir.Test.Fake.release(fake, with_text)

  Telixir.Test.Fake.assert_sent(fake, "@ana", "Offer saved")
  Telixir.Test.Fake.refute_sent(fake, "@ana", ~r/no description/)
end
```

Messages delivered without `:hold` arrive at once.

### What the fake doesn't cover

- History and chat lists (`messages.getHistory`, `messages.getDialogs`), downloads, forwards and
  reactions aren't faked yet. They answer `METHOD_NOT_FAKED`.
- It answers in the client's own shapes. It tells you that your bot's logic is right, not that
  Telegram accepts everything it sends: a short live run before a release is still worth it.

## Live, with a real account

`use Telixir.Test.Case` drives a real bot from a real account. Run it yourself before a
release, not in CI: it needs a session that is a full login to the account. Two runs at once
would read each other's messages, so a second run with the same session file, on the same machine,
stops at once and says which process has it. The setup is in the
[`telixir_test` README](https://github.com/vasilemosanGMAIL/telixir/blob/main/apps/telixir_test/README.md).

### Sequences, and replies that must not come

These work live and on a fake. Other messages may come between, and the transcript has them all:

```elixir
send!(chat, "/submit")
assert_replies(chat, [~r/Received/, ~r/Confirmed/], refute: ~r/Rejected/, timeout: 60_000)
refute_reply(chat, ~r/Rejected/, timeout: 5_000)
```

`refute_reply/3` waits its whole `:timeout` and returns the other messages that came. Without a
pattern, `refute_reply/2` allows none.

### Live test pacing and teardown

Configure request deadlines separately from bot reply waits:

```elixir
use Telixir.Test.Case,
  chat: "@my_bot",
  account: :agent,
  pace: 2_500,
  timeout: 30_000,
  request_timeout: 650_000

setup %{chat: chat} do
  Telixir.Test.Case.on_exit_chat(chat, fn fresh ->
    send!(fresh, "/cancel")
    assert_reply(fresh, "Cancelled")
  end)

  :ok
end
```

The teardown receives a fresh live conversation after the test exits. Register it before
creating remote state and capture the identifiers your application's cleanup needs. Its
messages join the original transcript and message cleanup; raised errors fail the test.
The hook always closes its conversation. Per-test fakes stop before exit callbacks and
therefore do not support this live-only hook.

Pacing persists across tests and modules for the same account and resolved chat. It is
local to the BEAM instance; separate accounts or peers have independent reservations.
One timestamp per account/peer is retained until the application stops, so a later module
can safely increase its pacing interval even after a long idle period.
It reduces send bursts but does not guarantee Telegram won't return `FLOOD_WAIT`.
`:request_timeout` applies to text, buttons, media uploads, reset and message deletion;
per-call `timeout:` overrides it. If omitted, existing operation defaults stay unchanged.
For direct requests, including edits, pass `Telixir.Test.Chat.request_options(chat, opts)` as the
options. `:timeout` still controls reply assertions. ExUnit's own test timeout must also
allow enough time for the flow and any configured flood-wait retries.

Edit a message sent by the test with the same pacing, deadline and transcript:

```elixir
sent = send!(chat, "Price: 500 EUR")
edited = edit!(sent, "Price: 600 EUR")
```

This sends an edit, whereas `assert_edit` waits for an edit made by the bot. It also works
on a fake, where the edit reaches the bot's `handle_edit/2` handler. Editing another chat,
another client's message, or a bot reply is rejected.

Configure one redactor on the case (or `Chat.open/3` / `open_fake/3`) for Telixir.Test's text
transcript, generated assertion errors and exports:

```elixir
use Telixir.Test.Case, chat: "@my_bot", redact: &MyApp.TestRedaction.mask/1
```

A per-export redactor adds masking after the case policy; it cannot disable that policy.
A redactor that raises, throws or returns a non-string fails with a generic message that
omits the original input and exception. This covers Telixir.Test-generated diagnostics; direct
logging and assertions written by the test still need their own data handling.

`edit!` accepts messages registered with the current chat. Send helpers register their
messages automatically. Explicitly adopt a message sent through `Telixir` before editing it:

```elixir
{:ok, sent} = Telixir.send_message(client, "@my_bot", "Draft")
Telixir.Test.Chat.track(chat, [sent])
edit!(sent, "Updated draft")
```

Tracking also opts the message into cleanup. Messages from earlier runs stay outside the
current chat's edit/cleanup set until explicitly adopted.

Export an allowlisted transcript as JSON (or `format: :map`) before the chat closes:

```elixir
json = Telixir.Test.Chat.export_transcript(chat, redact: &MyApp.TestRedaction.mask/1)
File.write!("telegram-transcript.json", json)
```

Exports preserve event order, distinguish sent edits from bot edits, and include message
ids, text summaries, media types and button labels. They omit clients, sessions, raw TL
objects, access hashes, file references and callback data/URLs. Text summaries are limited
to 300 characters and controls are escaped. Conversation text can still contain personal
or application data: use synthetic fixtures and a `:redact` function for CI artifacts.
The function runs on every exported text field, before truncation and escaping.
