# Bots

A bot is a client like any other: it logs in with a token instead of a phone, and handles what
people send it in a `Telixir.Handler`. Over MTProto a bot has no webhook and no HTTP polling; the
updates arrive on the client's own connection.

One token must be served by one running app only: two would take each other's updates.

## Log in

A bot account logs in with the token [@BotFather](https://t.me/BotFather) gave it. The token
is a secret, like the `api_hash`:

```elixir
{:ok, %Telixir.User{bot?: true}} = Telixir.login(:shop_bot, bot_token: System.fetch_env!("BOT_TOKEN"))
```

The session is stored like a user's, so the token is only sent once. A bot that runs in a
supervision tree can instead pass `bot_token:` to the client: it logs in by itself when it
starts, retrying network and server errors (see [Phoenix](phoenix.md)).

`Telixir.login/2` on a client that's already logged in returns the account when it's the one asked
for, and `{:error, %Telixir.Error{type: :account_mismatch}}` when the stored session is another
account's.

## Handle messages

```elixir
defmodule MyApp.AgentInbox do
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "/offer " <> query} = msg, _state),
    do: Telixir.reply(msg, MyApp.Offers.render(query))

  def handle_message(%Telixir.Message{} = msg, count) do
    MyApp.Leads.record(msg.chat_id, msg.sender, msg.text)
    {:state, (count || 0) + 1}
  end
end

children = [
  {Telixir, name: :agent_42, ...},
  {MyApp.AgentInbox, client: :agent_42}
]
```

- Each chat's messages run in order; different chats run at the same time.
- `{:state, new_state}` changes the chat's state. `:ok`, `{:ok, _}` and `{:error, _}` keep
  it, so a callback can end with `Telixir.reply/3`; an error logs a warning with its type.
- The state (`count` here) is per chat, and lives while the chat is active: keep what must
  last in your database.
- A callback that raises is logged without the message's content, and the chat goes on.
- Your own messages are skipped unless you pass `outgoing: true`.
- `handle_edit/2` gets edits, `handle_delete/2` deletions (`Telixir.Deleted`, in their chat's
  lane), and `handle_update/3` everything else, raw.
- Telegram doesn't say which private chat or basic group a deletion is from; the handler
  finds it among the last 1,000 messages it saw (`:recent_messages`), else `chat_id` is
  `nil`.

See `Telixir.Handler` for the options (queue limits, idle timeout).

## Buttons and button presses

Buttons go in rows: a list of lists of `Telixir.Button`. `:buttons` works on `Telixir.send_message/4`,
`Telixir.reply/3`, `Telixir.send_photo/4` and the other sends, and on `Telixir.edit_message/3`:

```elixir
Telixir.send_message(:shop_bot, chat, "Which type?",
  buttons: [
    [Telixir.Button.callback("House", "type:house"), Telixir.Button.callback("Flat", "type:flat")],
    [Telixir.Button.url("All listings", "https://example.com/listings")]
  ]
)
```

A press reaches `handle_callback/2` as a `Telixir.Callback`, in its chat's lane. Answer it (the
user's app shows a spinner until you do), and edit the message the button was on:

```elixir
defmodule MyApp.ShopBot do
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{} = msg, _state) do
    case Telixir.Message.command(msg) do
      {"start", _args} -> Telixir.reply(msg, "Hi! Try /offer 3 rooms")
      {"offer", query} -> Telixir.reply(msg, MyApp.Offers.render(query), buttons: MyApp.Offers.types())
      _other -> :ok
    end
  end

  @impl Telixir.Handler
  def handle_callback(%Telixir.Callback{data: "type:" <> type} = callback, _state) do
    Telixir.answer(callback, "Saved")
    Telixir.edit_message(callback, "Type: #{type}", buttons: [])
  end
end
```

- `Telixir.Message.command/1` returns `{"offer", "3 rooms"}` for `/offer@shop_bot 3 rooms`, and
  `nil` for text that isn't a command.
- `Telixir.answer/3` shows a toast, or an alert with `alert: true`, or opens a `url:`.
- `buttons: []` on an edit removes the buttons. An edit takes inline buttons only.
- `Telixir.callback_message/2` fetches the message the button was under, and
  `Telixir.reply(callback, text)` sends to its chat.
- Reply keyboards (`Telixir.Button.text/1`, `request_phone/1`, `request_location/1`) take
  `keyboard: [resize: true, one_time: true, placeholder: "..."]`. `buttons: :remove` hides
  the keyboard, and `buttons: :force_reply` asks for a reply.

## Commands

`c:Telixir.Handler.handle_command/4` gets this bot's commands already split into name and arguments. In a
group, a command for another bot (`/offer@other_bot`) isn't one of yours:

```elixir
def handle_command("start", _args, msg, _state), do: Telixir.reply(msg, "Hi! Try /offer 3 rooms")
def handle_command("offer", query, msg, _state), do: Telixir.reply(msg, MyApp.Offers.render(query))
def handle_command(_other, _args, _msg, _state), do: :ok
```

The menu Telegram shows next to the message field is set once, for example at deploy:

```elixir
:ok = Telixir.set_commands(:shop_bot, [{"start", "Start over"}, {"offer", "Find an offer"}])
```

## Next

- A bot that asks several questions in a row: [Multi-step dialogs](dialogs.md).
- Running it in your application: [Phoenix](phoenix.md).
- Testing it without a network: [Testing](testing.md).
