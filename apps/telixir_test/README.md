# telixir_test

Tests of Telegram bots from ExUnit, in two ways:

- **offline**, against a fake Telegram inside your test (`Telixir.Test.Fake`): fast, no account and no
  network, for CI;
- **live**, driven by a real account against a real bot: the flows your users go through
  (commands, buttons, photos, the bot's answers), run by hand before a release.

```elixir
{:telixir_test, "~> 0.3.0", only: :test}
```

It works with Elixir 1.18 or later on OTP 27 or later, and brings the
[`telixir`](https://hexdocs.pm/telixir) client with it.

## Offline

```elixir
test "answers /start" do
  fake = Telixir.Test.Fake.start(handlers: [MyApp.EchoBot])

  Telixir.Test.Fake.deliver(fake, "@ana", "/start")
  Telixir.Test.Fake.assert_sent(fake, "@ana", "Send me something")
end
```

The test can also choose the order in which messages arrive, to reproduce a race. Here the photo
without text comes before the one with the album's caption:

```elixir
[with_text, plain] =
  Telixir.Test.Fake.deliver_album(fake, "@ana", [:photo, :photo], caption: "3 rooms", hold: true)

Telixir.Test.Fake.release(fake, plain)
Telixir.Test.Fake.release(fake, with_text)
Telixir.Test.Fake.assert_sent(fake, "@ana", "Offer saved")
Telixir.Test.Fake.refute_sent(fake, "@ana", ~r/no description/)
```

## Live

```elixir
defmodule MyApp.E2E.TicketTest do
  use Telixir.Test.Case, chat: "@my_support_bot", account: :agent, reset: "/cancel"

  @tickets [
    {"report a bug", "Bug", "Title: It crashes\nVersion: 1.2", ~r/Ticket #\d+ created/},
    {"a bug without a version", "Bug", "Title: It crashes", ~r/Version is missing/}
  ]

  for {name, type, form, expected} <- @tickets do
    test name, %{chat: chat} do
      send!(chat, "/new")
      chat |> assert_reply(~r/What is it about/) |> click!(unquote(type))
      assert_reply(chat, ~r/Fill in the form/, skip: 1)
      send!(chat, unquote(form))
      send_photos!(chat, Path.wildcard("test/fixtures/screenshots/*.jpg"))
      send!(chat, "/submit")
      assert_reply(chat, unquote(Macro.escape(expected)), timeout: 60_000, skip: 1)
    end
  end
end
```

When a step fails, you see the whole conversation:

```
no reply matching ~r/Ticket #\d+ created/ within 60000 ms

Conversation with @my_support_bot, oldest first:
  → /new
  ← "What is it about?" [buttons: Bug | Question | Idea]
  → (pressed "Bug")
  ← "Fill in the form and send it"
  → Title: It crashes\nVersion: 1.2
  → (3 photos)
  → /submit
  ← "Something went wrong, try again later"
```

## Setting up live tests

1. **A test bot.** Create a separate bot with @BotFather and run your app with its token while
   the suite runs. One token must never be served by two running apps.
2. **A test account.** Telegram's test servers no longer accept test phone numbers, so use a
   dedicated real account (a second SIM, say), linked to a test user of your app.
3. **Secrets, in the environment only:**
   - `TG_API_ID` and `TG_API_HASH`, from my.telegram.org under "API development tools". The
     test and production configurations shown there aren't needed.
   - `TG_SESSION_KEY`, which you create yourself, once (Telegram doesn't give it): 32 random
     bytes in base64 that encrypt the session file. Keep it, since a session can only be
     read with the key it was saved with. In PowerShell, this saves one for your user (open
     a new terminal afterwards):

     ```powershell
     [Environment]::SetEnvironmentVariable("TG_SESSION_KEY", [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)), "User")
     ```

     Elsewhere, run `openssl rand -base64 32` once and set `TG_SESSION_KEY` to its output
     from your secret store.
4. **The account,** in `config/test.exs`:

   ```elixir
   config :telixir_test, accounts: [agent: [session: "~/.tg_test/agent.session"]]
   ```

   then log it in once:

   ```sh
   mix telixir.login agent            # QR code; needs {:eqrcode, "~> 0.3.0"} in your deps
   mix telixir.login agent --phone    # or by phone number and code
   ```

   Run it in the Mix environment of your choice (dev, test, uat...). That environment must have
   both the dependency (its `only:` option) and the account's config (`config/uat.exs` for uat,
   say): without the dependency, Mix doesn't know the task. Name the environment once, in your
   project's `mix.exs`:

   ```elixir
   def cli, do: [preferred_envs: ["telixir.login": :test]]
   ```

   A `MIX_ENV` that's set still wins, so `MIX_ENV=uat mix telixir.login agent` uses uat (in
   PowerShell, run `$env:MIX_ENV = "uat"` first). In an umbrella, it goes in the root `mix.exs`.

   The session stays outside the project: the task refuses a path git would commit.
5. **Keep it out of plain `mix test`** with `ExUnit.start(exclude: [:telegram_e2e])` in
   `test/test_helper.exs`, and run it yourself before a release:

   ```sh
   mix test --only telegram_e2e
   ```

## Is the bot up?

A bot that's down fails every test, each after its own timeout. With `:ready`, the suite asks it
once, before the first test:

```elixir
use Telixir.Test.Case,
  chat: "@my_support_bot",
  account: :agent,
  ready: {"/help", ~r/Commands/, timeout: 60_000}
```

If no matching message comes in time, the tests fail at once with that reason, in the other modules
with the same `:ready` too. Each module also asks Telegram whether the account is still logged in,
so a session ended from your phone is reported as that, with the command to log in again.

## Where the time goes

`Telixir.Test.TimeProfile`, an optional formatter, prints it at the end of a live run:

```elixir
# test/test_helper.exs
ExUnit.start(
  exclude: [:telegram_e2e],
  formatters: [ExUnit.CLIFormatter, Telixir.Test.TimeProfile]
)
```

```text
Time profile of 42 live tests: 180.4 s
  pacing                  129.9 s  72%  (212 sends)
  FLOOD_WAIT               12.0 s   7%  (2 waits)
  requests to Telegram     14.1 s   8%  (240 requests)
  the bot and the tests    24.4 s  14%
```

and the slowest tests under it. For a report of your own, use the events it's made from. Sends to
one chat are spaced (`:pace`, 500 ms by default), and each paced send emits a `:telemetry` event with the time it waited:

```elixir
# test/test_helper.exs
:telemetry.attach(
  "pacing",
  [:telixir_test, :pace, :stop],
  fn _event, %{duration: duration}, %{account: account}, _config ->
    ms = System.convert_time_unit(duration, :native, :millisecond)
    IO.puts("#{account} waited #{ms} ms to send")
  end,
  nil
)
```

`Telixir.Test.Telemetry` describes it. Requests and flood waits have events too: see
`Telixir.Telemetry`.

## Reports in CI

Telixir.Test doesn't choose a reporter: ExUnit's formatters belong to your project. For the JUnit
XML that Azure DevOps, GitLab or Jenkins turn into test charts (pass rate, new and existing
failures, duration, history per test), add the formatter as a test-only dependency. CI runs the
offline tests; the live ones stay on your machine, because the session file is a full login to the
account.

```elixir
# mix.exs
{:junit_formatter, "~> 3.4", only: :test}
```

```elixir
# config/test.exs
config :junit_formatter,
  report_dir: "_build/test-results",
  automatic_create_dir?: true,
  # In an umbrella, each app writes its own file.
  prepend_project_name?: true
```

and turn it on in CI only. `TF_BUILD` is set by Azure Pipelines; most other CI systems set
`CI`:

```elixir
# test/test_helper.exs
formatters = if System.get_env("TF_BUILD"), do: [JUnitFormatter], else: []
ExUnit.configure(formatters: formatters ++ [ExUnit.CLIFormatter])
ExUnit.start(exclude: [:telegram_e2e])
```

An Azure Pipelines job:

```yaml
- script: mix test
  env:
    MIX_ENV: test

- task: PublishTestResults@2
  condition: succeededOrFailed()   # publish the failures too
  inputs:
    testResultsFormat: JUnit
    testResultsFiles: "_build/test-results/*.xml"
    mergeTestResults: true
    testRunTitle: Bot tests
```

Good to know:

- **The formatter reports excluded tests as skipped.** Keep the live tests in a folder of their own
  (`test/e2e`), and give CI the folders to run, so they don't show up in the charts.
- **Keep test names stable**, with no dates or random values in them. CI follows a test's
  history, and tells a new failure from a known one, by module and test name. Data-driven
  names like `"creates a ticket: report a bug"` are fine.
- **A failure's report carries the test's conversation.** Control characters are escaped,
  so the XML stays valid. CI keeps the report with the run, so send only fake data in tests:
  no real names or phone numbers.
- **One live run at a time per account.** Two runs talking to the same bot as the same user would
  read each other's replies, so a second one with the same session file stops at once and says
  which process has it. It can't know about the account's use on a phone, or with a copy of the
  session elsewhere.

## What a test gets

- `use Telixir.Test.Case, chat: ..., account: ...`: one client per module from the saved session,
  a fresh chat per test, an optional `reset:` command before each test, tests in order. A
  suite talks only to the chat it names. `cleanup: true` deletes each test's messages after
  it, so the chat doesn't fill up run after run.
- `send!/3`, `send_photos!/3`, `send_files!/3`: send, recorded in the transcript.
- `assert_reply/3`: the bot's next message, matching a regex, a substring or a function;
  `skip:` lets other messages come first, `timeout:` waits longer for slow steps.
- `assert_replies/3`: several replies in order, with others between; `refute:` names one that must
  not come.
- `refute_reply/3`: no reply matching a pattern within `timeout:`, though others may come, and
  `refute_reply/2` (`timeout:`): no reply at all.
- `assert_edit/3`, `click!/3` (inline buttons and reply
  keyboards), `assert_answer/2` (the answer to a pressed button).
- `fake: [handlers: [MyApp.Bot]]` runs the same tests offline on a `Telixir.Test.Fake`, with no
  account and no tag (`async: true` allowed); see `Telixir.Test.Case`.
- Sends are spaced (500 ms by default) so long suites stay within Telegram's limits.

Built on the [`telixir`](https://github.com/vasilemosanGMAIL/telixir) client.
