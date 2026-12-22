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
end
