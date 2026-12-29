defmodule Telixir.Test.Case do
  @moduledoc """
  An ExUnit case for live end-to-end tests of a Telegram bot (or any chat), driven by a real
  account:

      defmodule MyApp.E2E.TicketTest do
        use Telixir.Test.Case, chat: "@my_support_bot", account: :agent, reset: "/cancel"

        test "a ticket is created", %{chat: chat} do
          send!(chat, "/new")
          chat |> assert_reply(~r/What is it about/) |> click!("Bug")
          assert_reply(chat, ~r/Fill in the form/, skip: 1)
        end
      end

  Options:

    * `:chat` - the bot (or chat) the tests talk to, as `Telixir.Peer` names it (required). The
      tests can talk to no one else, so a suite can't message real people by mistake
    * `:account` - the `Telixir.Test.Account` to drive it with (default `:default`)
    * `:ready` - checks that the bot answers before the first test:
      `ready: {"/help", ~r/Commands/, timeout: 60_000}` sends the command and waits for a
      message that matches (a pattern of `Telixir.Test.Match`), skipping others. `:timeout`
      defaults to the case's; give a bot that's just waking up more. If it doesn't answer, the
      module's tests fail with that reason. The check runs once per `mix test` for an account,
      chat and command: the other modules with the same ones share its result, so a bot that's
      down costs one wait. Default: no check
    * `:reset` - a command sent before each test (`"/cancel"`, say); the bot's answers to
      it are read and dropped, so each test starts clean
    * `:pace` - the least ms between two sends for the same account and chat (default 500),
      shared across tests, modules and teardown conversations
    * `:request_timeout` - timeout in ms for text, buttons, uploads, reset and message
      cleanup. Per-call `timeout:` takes precedence. Omit it to keep each operation's
      existing default. For direct `Telixir` calls, use `Telixir.Test.Chat.request_options/2`
    * `:redact` - arity-one string redactor for Telixir.Test transcripts, generated errors and
      exports (default `nil`, keeps text). It is inherited by teardown; per-export
      masking adds to it. It does not intercept the test's own logging or assertions
    * `:timeout` - how long a wait lasts by default, in ms (default 10 s)
    * `:cleanup` - `true` deletes, after each test, the messages it sent and read (the
      reset's too), for everyone where Telegram allows it (`Telixir.delete_messages/4`), so the
      chat doesn't fill up run after run. Messages a test sends with `Telixir` functions directly
      aren't known to it: note them with `Telixir.Test.Chat.track/2`. Default `false`: a failed
      test's chat stays as it was, to look at
    * `:async` - only `false` live: one account and one chat can't take parallel tests. On a
      fake, `true` runs the module's tests in parallel with other modules
    * `:fake` - runs the tests offline, against a `Telixir.Test.Fake` started per test, instead of
      the live bot: `fake: [handlers: [MyApp.Bot]]`. Its options are those of
      `Telixir.Test.Fake.start/1`, plus `:as`, the user the test is (default `"@tester"`); the
      fake's account is the bot named by `:chat`. `nil` or `false` runs live

  What it does:

    * tags the module `:telegram_e2e`: exclude it in `test_helper.exs`
      (`ExUnit.start(exclude: [:telegram_e2e])`) and run it with
      `mix test --only telegram_e2e`
    * runs the module's tests one after another
    * takes the account's session for this run: a second run with the same session file, from
      another terminal, fails at once and says so, since two would read each other's replies.
      The lock ends with the run, even one that's killed (but one killed in a container that
      shares the session's folder leaves a file to delete: the error names it). Computers
      or containers that share the folder need different host names. It can't know
      about the account's use on a phone, or from a copy of the session elsewhere
    * once per module, starts the account's client from its saved session and checks, with a
      request to Telegram, that it's still logged in (if not, the error has the
      `mix telixir.login` command to run) and that the chat exists; then the `:ready` check
    * before each test, opens a `Telixir.Test.Chat` with the chat (the `chat` in the context) and
      imports `Telixir.Test.Actions`, `Telixir.Test.Assertions` and `Telixir.Test.Buttons`

  ## The same test, offline and live

  With `:fake`, nothing goes to Telegram: there's no account, no `:telegram_e2e` tag, no
  pace, `:ready`, `:reset` and `:cleanup` do nothing (each test has a new fake), and the context also
  has the `fake`, for `Telixir.Test.Fake`'s own checks. The helpers mean the same in both modes, so
  one module can run offline by default and live on demand:

      use Telixir.Test.Case,
        chat: "@my_support_bot",
        reset: "/cancel",
        fake: unless(System.get_env("TG_LIVE"), do: [handlers: [MyApp.SupportBot]])

  `:fake` is read when the test module compiles.
  """

  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Teardown

  @options [
    :chat,
    :account,
    :ready,
    :reset,
    :pace,
    :timeout,
    :request_timeout,
    :redact,
    :cleanup,
    :async,
    :fake
  ]

  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, @options)
    _chat = Keyword.fetch!(opts, :chat)
    {fake, rest} = Keyword.pop(opts, :fake)
    {async, settings} = Keyword.pop(rest, :async, false)

    quote do
      @telixir_test_fake unquote(fake)
      unquote(Setup).async!(unquote(async), @telixir_test_fake)

      use ExUnit.Case, async: unquote(async)

      import Telixir.Test.Actions
      import Telixir.Test.Assertions
      import Telixir.Test.Buttons

      unless @telixir_test_fake, do: @moduletag(:telegram_e2e)

      setup_all do
        unquote(Setup).start_account(unquote(settings), @telixir_test_fake)
      end

      setup context do
        unquote(Setup).open_chat(context, unquote(settings), @telixir_test_fake)
      end
    end
  end

  @doc """
  Registers a live-chat teardown, run by ExUnit after the test process exits. Receives a
  freshly opened conversation on the same client and peer, with the original transcript,
  tracked messages, pacing and timeouts. It always closes that conversation, even when
  the callback raises; callback errors fail the test. Register from setup or the test:

      Telixir.Test.Case.on_exit_chat(chat, fn fresh ->
        Telixir.Test.Actions.send!(fresh, "/cancel")
        Telixir.Test.Assertions.assert_reply(fresh, "Cancelled")
      end)

  Register before creating remote state, so failed tests also clean up. Capture any
  application-specific cleanup identifiers in the callback. Runs before the case's
  message deletion and transcript close. Only live chats support this hook: a per-test
  fake and its handlers stop with the test's supervisor before ExUnit's exit callbacks.
  """
  @spec on_exit_chat(Telixir.Test.Chat.t(), (Telixir.Test.Chat.t() -> term())) :: :ok
  def on_exit_chat(chat, callback), do: Teardown.register(chat, callback)
end
