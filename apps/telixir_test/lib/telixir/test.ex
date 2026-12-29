defmodule Telixir.Test do
  @moduledoc """
  Live end-to-end tests of Telegram bots (or any chat), driven by a real account from ExUnit:
  the flows your users go through (commands, buttons, photos, the bot's answers), run
  against a real bot before you push.

      defmodule MyApp.E2E.TicketTest do
        use Telixir.Test.Case, chat: "@my_support_bot", account: :agent, reset: "/cancel"

        test "a bug report gets a ticket", %{chat: chat} do
          send!(chat, "/new")
          chat |> assert_reply(~r/What is it about/) |> click!("Bug")
          assert_reply(chat, ~r/Fill in the form/, skip: 1)
          send!(chat, "Title: It crashes\\nVersion: 1.2")
          send_photos!(chat, Path.wildcard("test/fixtures/screenshots/*.jpg"))
          send!(chat, "/submit")
          assert_reply(chat, ~r/Ticket #\\d+ created/, timeout: 60_000)
        end
      end

  ## Setting up

    1. **A test bot.** Create a separate bot with @BotFather for the suite, and run your app
       with its token while the suite runs. One token must never be served by two running
       apps (they'd take each other's updates).
    2. **A test account.** Telegram's test servers no longer accept test phone numbers, so
       suites use a real account on the production servers: a dedicated one (a second SIM,
       say), linked to a test user of your app as a real user would be.
    3. **Credentials and key**, in the environment, never in files: `TG_API_ID` and
       `TG_API_HASH` (from my.telegram.org), and `TG_SESSION_KEY`, a key you create yourself
       (32 random bytes in base64) that encrypts the session file: see `Telixir.Test.Account`.
    4. **The account**, in `config/test.exs`, then logged in once:

           config :telixir_test, accounts: [agent: [session: "~/.tg_test/agent.session"]]

       and `mix telixir.login agent` (by QR code, with the optional `:eqrcode` dependency, or
       `--phone`). The Mix environment is your choice (dev, test, uat...): put the package and
       the config in it, and set `MIX_ENV` to it when you log in and run the suite.
    5. **Exclude the suite from plain `mix test`** in `test/test_helper.exs`,
       `ExUnit.start(exclude: [:telegram_e2e])`, and run it with
       `mix test --only telegram_e2e` yourself before a release. Not in CI: the session is a
       full login to the account.

  ## Reports in CI

  Telixir.Test doesn't choose a reporter: ExUnit's formatters belong to your project. For the
  JUnit XML that Azure DevOps, GitLab or Jenkins chart (pass rate, new failures, history per
  test), add the test-only `{:junit_formatter, "~> 3.4", only: :test}` and turn it on in CI
  only (`TF_BUILD` is set by Azure Pipelines, `CI` by most others):

      # test/test_helper.exs
      formatters = if System.get_env("TF_BUILD"), do: [JUnitFormatter], else: []
      ExUnit.configure(formatters: formatters ++ [ExUnit.CLIFormatter])
      ExUnit.start(exclude: [:telegram_e2e])

  Then:

    * **The formatter reports excluded tests as skipped**: keep the live tests in a folder of
      their own (`test/e2e`), and give CI the folders to run.
    * **Keep test names stable** (no dates or random values in them): CI follows a test's
      history, and tells new failures from known ones, by module and test name.
    * **A failure's report carries the test's conversation** (`Telixir.Test.Transcript`), with
      control characters escaped so the XML stays valid. CI keeps it with the run, so send
      only fake data in tests.

  A complete Azure Pipelines example is in `apps/telixir_test/README.md`, in the repository.

  ## The pieces

    * `Telixir.Test.Case` - the case template: one client per module, a fresh `Telixir.Test.Chat` per
      test, an optional check that the bot is up, an optional reset command, tests in order;
      with `:fake`, the same tests offline
    * `Telixir.Test.Actions` - `send!`, `send_photos!`, `send_files!`
    * `Telixir.Test.Assertions` - `assert_reply`, `assert_replies`, `refute_reply`, `assert_edit`,
      `assert_answer`; a failure prints the test's conversation (`Telixir.Test.Transcript`)
    * `Telixir.Test.Buttons` - `click!`
    * `Telixir.Test.Fake` - an offline fake Telegram, for unit tests of a bot's handlers in CI,
      with no account and no network
    * `Telixir.Test.Account` - accounts, credentials and session files
    * `Telixir.Test.Telemetry` - the time spent on pacing, as a `:telemetry` event
    * `Telixir.Test.TimeProfile` - an optional ExUnit formatter: where a live run's time went
    * `Telixir.Test.Cleanup` - deletes what a test sent and read (`cleanup: true`)
    * `mix telixir.login` - logs an account in once

  Sends are spaced (`:pace`, 500 ms by default) and Telegram's short flood waits are waited
  out by the client, so a long suite stays within Telegram's limits. Keep suites to your own
  bots and accounts.
  """
end
