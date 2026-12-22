defmodule Telixir.MessageCommandTest do
  # Telixir.Message.command/1 matches binaries instead of running a regex; it must
  # answer as the regex version did, for any text.
  use ExUnit.Case, async: true
  use ExUnitProperties

  property "agrees with the regex version on any text" do
    piece =
      StreamData.one_of([
        StreamData.string(:alphanumeric, max_length: 40),
        StreamData.member_of(["/", "@", " ", "\n", "_", "é", "-", "  ", "\t", "/start"])
      ])

    check all(pieces <- StreamData.list_of(piece, max_length: 6)) do
      text = Enum.join(pieces)

      for candidate <- [text, "/" <> text] do
        message = %Telixir.Message{id: 1, chat_id: 7, text: candidate}
        assert Telixir.Message.command(message) == regex_command(candidate), inspect(candidate)
      end
    end
  end

  test "names of 1 to 32 characters, @bot dropped, arguments trimmed" do
    long = String.duplicate("a", 32)

    for {text, expected} <- [
          {"/#{long}", {long, ""}},
          {"/#{long}a", nil},
          {"/", nil},
          {"/@bot", nil},
          {"/start@bot payload", {"start", "payload"}},
          {"/offer\n3 rooms\n", {"offer", "3 rooms"}},
          {"/café", nil},
          {nil, nil}
        ] do
      assert Telixir.Message.command(%Telixir.Message{id: 1, chat_id: 7, text: text}) == expected
    end
  end

  # The implementation with a regex.
  defp regex_command("/" <> rest) do
    [head | args] = String.split(rest, [" ", "\n"], parts: 2)
    [name | _bot] = String.split(head, "@", parts: 2)
    arguments = Enum.join(args)
    if Regex.match?(~r/^[A-Za-z0-9_]{1,32}$/, name), do: {name, String.trim(arguments)}
  end

  defp regex_command(_text), do: nil
end
