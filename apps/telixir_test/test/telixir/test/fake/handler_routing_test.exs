defmodule Telixir.Test.Fake.HandlerRoutingTest do
  # Telixir.Handler's command routing and :rate_limit, end to end on Telixir.Test.Fake.
  use ExUnit.Case, async: true

  alias Telixir.Test.Fake

  defmodule CommandBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_command("offer", query, msg, _state), do: Telixir.reply(msg, "Offer: #{query}")

    def handle_command("tags", args, msg, _state),
      do: Telixir.reply(msg, Enum.join(OptionParser.split(args), "|"))

    def handle_command(other, _args, msg, _state), do: Telixir.reply(msg, "Unknown: #{other}")

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: text} = msg, _state),
      do: Telixir.reply(msg, "Text: #{text}")
  end

  # Commands only: every other message is skipped.
  defmodule CommandsOnlyBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_command(command, _args, msg, _state), do: Telixir.reply(msg, "Command: #{command}")
  end

  defmodule LimitedBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(msg, _state),
      do: Telixir.reply(msg, "Got: #{msg.text}", buttons: [[Telixir.Button.callback("Ok", "ok")]])

    @impl Telixir.Handler
    def handle_callback(callback, _state), do: Telixir.answer(callback, "Noted")

    @impl Telixir.Handler
    def handle_limited(%Telixir.Message{} = msg, _state), do: Telixir.reply(msg, "Slow down")

    def handle_limited(%Telixir.Callback{} = callback, _state),
      do: Telixir.answer(callback, "Too fast")
  end

  defmodule QuietLimitedBot do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(msg, _state), do: Telixir.reply(msg, "Got: #{msg.text}")
  end

  describe "handle_command/4" do
    test "gets this bot's commands, with or without its name; the rest go to handle_message" do
      fake = Fake.start(handlers: [CommandBot])
      group = Fake.supergroup(fake, "Listings")

      Fake.deliver(fake, "@ana", "/offer 3 rooms")
      Fake.assert_sent(fake, "@ana", "Offer: 3 rooms")

      Fake.deliver(fake, "@ana", "/offer@Test_Bot  2 rooms ", chat: group)
      Fake.assert_sent(fake, group, "Offer: 2 rooms")

      Fake.deliver(fake, "@ana", "/offer@other_bot 1 room", chat: group)
      Fake.assert_sent(fake, group, "Text: /offer@other_bot 1 room")

      Fake.deliver(fake, "@ana", ~s(/tags garden "near park"))
      Fake.assert_sent(fake, "@ana", "garden|near park")

      Fake.deliver(fake, "@ana", "/nope")
      Fake.assert_sent(fake, "@ana", "Unknown: nope")

      Fake.deliver(fake, "@ana", "50/50 split")
      Fake.assert_sent(fake, "@ana", "Text: 50/50 split")
    end

    test "without handle_message, other messages are skipped" do
      fake = Fake.start(handlers: [CommandsOnlyBot])

      Fake.deliver(fake, "@ana", "hello")
      Fake.deliver(fake, "@ana", "/start")
      Fake.assert_sent(fake, "@ana", "Command: start")
      Fake.refute_sent(fake, "@ana")
    end
  end

  describe ":rate_limit" do
    test "past the limit, a sender's messages and presses go to handle_limited/2" do
      fake = Fake.start(handlers: [{LimitedBot, rate_limit: {2, 60_000}}])

      Fake.deliver(fake, "@ana", "one")
      first = Fake.assert_sent(fake, "@ana", "Got: one")
      Fake.deliver(fake, "@ana", "two")
      Fake.assert_sent(fake, "@ana", "Got: two")
      Fake.deliver(fake, "@ana", "three")
      Fake.assert_sent(fake, "@ana", "Slow down")

      assert %Telixir.CallbackAnswer{text: "Too fast"} = Fake.click(fake, first, "Ok")

      # Each sender has their own count, also in a group.
      group = Fake.group(fake, "Family")
      Fake.deliver(fake, "@bo", "hi", chat: group)
      Fake.assert_sent(fake, group, "Got: hi")
    end

    test "a new window starts the count again" do
      fake = Fake.start(handlers: [{LimitedBot, rate_limit: {1, 50}}])

      Fake.deliver(fake, "@ana", "one")
      Fake.assert_sent(fake, "@ana", "Got: one")
      Process.sleep(60)
      Fake.deliver(fake, "@ana", "two")
      Fake.assert_sent(fake, "@ana", "Got: two")
    end

    test "without handle_limited/2, the rest are skipped" do
      fake = Fake.start(handlers: [{QuietLimitedBot, rate_limit: {1, 60_000}}])

      Fake.deliver(fake, "@ana", "one")
      Fake.deliver(fake, "@ana", "two")
      Fake.assert_sent(fake, "@ana", "Got: one")
      Fake.refute_sent(fake, "@ana")
    end

    test "is checked when the handler starts" do
      for bad <- [{0, 1_000}, {1, 0}, 5, {1.5, 10}] do
        assert_raise ArgumentError, ~r/rate_limit/, fn ->
          Telixir.Handler.child_spec(QuietLimitedBot, client: :any, rate_limit: bad)
        end
      end

      assert %{id: _id} =
               Telixir.Handler.child_spec(QuietLimitedBot, client: :any, rate_limit: nil)
    end
  end
end
