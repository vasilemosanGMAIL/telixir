# Multi-step dialogs

A bot often needs a few answers in a row: which listing, which day, a confirmation. Other
libraries add scenes or a finite-state machine for this. With `Telixir.Handler` you don't need
one: each chat already has its own state, its own worker, and its updates in order. The
step the dialog is at *is* the chat's state.

## A dialog as the chat's state

```elixir
defmodule MyApp.Viewing do
  use Telixir.Handler

  # Where each chat starts, and where it goes back to.
  @impl Telixir.Handler
  def init_chat(_chat_id, _arg), do: :idle

  @impl Telixir.Handler
  def handle_command("viewing", _args, msg, _step) do
    Telixir.reply(msg, "Which listing? Send its number.")
    {:state, :listing}
  end

  def handle_command("cancel", _args, msg, _step) do
    Telixir.reply(msg, "Cancelled.")
    {:state, :idle}
  end

  def handle_command(_other, _args, msg, _step), do: Telixir.reply(msg, "Try /viewing")

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: text} = msg, :listing) do
    case Integer.parse(text || "") do
      {listing, ""} ->
        days = [
          [Telixir.Button.callback("Tomorrow", "day:tomorrow"), Telixir.Button.callback("Friday", "day:friday")]
        ]

        Telixir.reply(msg, "Which day?", buttons: days)
        {:state, {:day, listing}}

      _not_a_number ->
        Telixir.reply(msg, "Send the listing's number, like 42.")
    end
  end

  def handle_message(_msg, _step), do: :ok

  @impl Telixir.Handler
  def handle_callback(%Telixir.Callback{data: "day:" <> day} = press, {:day, listing}) do
    Telixir.answer(press, "Booked")
    Telixir.edit_message(press, "Viewing of #{listing}: #{day}")
    {:state, :idle}
  end

  # A press from an old dialog, after /cancel or a restart.
  def handle_callback(press, _step), do: Telixir.answer(press, "This has expired, send /viewing")
end
```

Each callback gets the step, and moves on by returning `{:state, next_step}`. Anything else
(`:ok`, `{:ok, message}`, an error) leaves the chat where it was, so a wrong answer, like a
word where a number was asked, just asks again.

Things to know:

  * **Every step needs a way out.** Handle `/cancel` in `c:Telixir.Handler.handle_command/4`, and
    answer a press that doesn't fit the step (the last clause above): the buttons of an old
    dialog stay under its message.
  * **The state is in memory.** A chat's worker stops after `:idle_timeout` without updates
    (5 minutes by default), and a restart loses it too. That's fine for a short dialog: the
    user starts again with `/viewing`. For a long one (a form over days), keep the step in
    your database, and load it in `c:Telixir.Handler.init_chat/2`, which runs when a chat's worker
    starts:

    ```elixir
    def init_chat(chat_id, _arg), do: MyApp.Dialogs.step(chat_id) || :idle
    ```

    and save it where you return `{:state, step}`.
  * **In a group, the state is the group's.** Several people can be in a dialog at once:
    keep a map by sender, `%{msg.sender_id => step}`, and use `callback.sender_id` for
    presses.
  * **Nothing runs twice at once in a chat**: the next update waits for the callback to
    return. A slow step (a long request, an email) holds up that chat only; hand it to a
    job queue if it takes seconds.
  * **Flooding**: `rate_limit: {3, 1_000}` in the handler's options stops one sender from
    pushing a chat through its steps faster than you'd answer, and
    `c:Telixir.Handler.handle_limited/2` can say so once.

## Asking from your own code: `Telixir.conversation/4`

The handler is for dialogs the other side starts. When *your* code starts one, as a user
account talking to another bot or a person, `Telixir.conversation/4` sends and waits in a
straight line:

```elixir
{:ok, price} =
  Telixir.conversation(:agent_42, "@listings_bot", fn conv ->
    Telixir.Conversation.send_message!(conv, "/price 42")
    Telixir.Conversation.get_response!(conv).text
  end)
```

While it's open, the other side's messages go to the conversation, not to the client's
handlers (unless it was opened with `handlers: :also`). Don't open one inside a handler's
callback to wait for the same chat's next message: the callback holds that chat's lane, so
its handler state above is the way.

## Testing a dialog

`Telixir.Test.Fake` runs the handler for real, step by step:

```elixir
fake = Telixir.Test.Fake.start(handlers: [MyApp.Viewing])

Telixir.Test.Fake.deliver(fake, "@ana", "/viewing")
Telixir.Test.Fake.assert_sent(fake, "@ana", "Which listing? Send its number.")
Telixir.Test.Fake.deliver(fake, "@ana", "42")
question = Telixir.Test.Fake.assert_sent(fake, "@ana", "Which day?")
Telixir.Test.Fake.click(fake, question, "Friday")
Telixir.Test.Fake.assert_edited(fake, "@ana", "Viewing of 42: friday")
```
