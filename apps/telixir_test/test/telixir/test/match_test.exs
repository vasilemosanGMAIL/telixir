defmodule Telixir.Test.MatchTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Match

  test "a string is contained in the text, and empty means no text" do
    assert Match.text?("Listing #12 created", "created")
    refute Match.text?("Listing #12 created", "deleted")
    refute Match.text?(nil, "created")

    assert Match.text?(nil, "")
    assert Match.text?("", nil)
    refute Match.text?("Saved", "")
    refute Match.text?("Saved", nil)
  end

  test "a regex matches the text, a missing one as empty" do
    assert Match.text?("Listing #12 created", ~r/#\d+/)
    assert Match.text?(nil, ~r/^$/)
    refute Match.text?(nil, ~r/./)
  end

  test "a function gets the message, and any truthy value matches" do
    message = %Telixir.Message{id: 1, chat_id: 2, text: "Hi", buttons: [[:ok]]}
    assert Match.message?(message, &match?([[_ok]], &1.buttons))
    assert Match.message?(message, fn _message -> :yes end)
    refute Match.message?(message, fn _message -> nil end)
    assert Match.message?(message, "H")
  end

  test "a pattern is checked first; a function's exception shows nothing of a redacted chat" do
    raising = fn %{text: "Rejected"} -> true end
    for pattern <- ["a", nil, ~r/a/, raising], do: assert(Match.check!(pattern) == pattern)

    for pattern <- [[~r/a/], :a, fn -> true end, 1] do
      assert_raise ArgumentError, ~r/a pattern is a string/, fn -> Match.check!(pattern) end
    end

    message = %Telixir.Message{id: 1, chat_id: 2, text: "private"}
    mistake = assert_raise ArgumentError, fn -> Match.check!(message) end
    assert mistake.message =~ "got a Telixir.Message"
    refute mistake.message =~ "private"

    garbled = "private" <> <<0xFF>>
    error = assert_raise ExUnit.AssertionError, fn -> Match.text?(garbled, ~r/x/u) end
    assert error.message == "~r/x/u can't be run on the text; details omitted"

    redact = fn text -> text end

    for {fun, what} <- [
          {raising, "raised FunctionClauseError"},
          {fn message -> raise message.text end, "raised RuntimeError"},
          {fn message -> throw(message) end, "stopped with throw"}
        ] do
      quiet = Match.check!(fun, redact)
      error = assert_raise ExUnit.AssertionError, fn -> Match.message?(message, quiet) end
      assert error.message == "the given function #{what}; details omitted"
    end

    assert Match.message?(%{message | text: "Rejected"}, Match.check!(raising, redact))
  end
end
