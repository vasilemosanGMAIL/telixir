defmodule Telixir.Test.TranscriptTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Transcript

  @bidi [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E] ++
          [0x2066, 0x2067, 0x2068, 0x2069]

  defp sent(text), do: Transcript.format("@bot", [{:sent, text}])

  defp described(text) do
    message = %Telixir.Message{id: 1, chat_id: 7, text: text}
    Transcript.describe(message)
  end

  defp escaped(char), do: "\\u" <> Base.encode16(<<char::16>>)

  test "C1 controls are escaped" do
    for char <- 0x80..0x9F do
      text = <<?a, char::utf8, ?b>>
      expected = "a" <> escaped(char) <> "b"
      assert sent(text) =~ "→ #{expected}"
      assert described(text) == ~s("#{expected}")
    end
  end

  test "bidirectional formatting characters are escaped, in texts and buttons" do
    for char <- @bidi do
      text = <<?a, char::utf8, ?b>>
      expected = "a" <> escaped(char) <> "b"
      assert sent(text) =~ "→ #{expected}"
      assert described(text) == ~s("#{expected}")
      button = %Telixir.Button{text: text, type: :callback, row: 0, column: 0}
      message = %Telixir.Message{id: 1, chat_id: 7, text: "x", buttons: [[button]]}
      assert Transcript.describe(message) == ~s("x" [buttons: #{expected}])
    end
  end

  test "line and paragraph separators and noncharacters are escaped, in every plane" do
    for char <- [0x2028, 0x2029, 0xFDD0, 0xFDEF, 0xFFFE, 0xFFFF] do
      text = <<?a, char::utf8, ?b>>
      assert sent(text) =~ "→ a" <> escaped(char) <> "b"
      assert described(text) == ~s("a#{escaped(char)}b")
    end

    assert sent(<<?a, 0x1FFFE::utf8, 0x10FFFF::utf8, ?b>>) =~ "→ a\\u{1FFFE}\\u{10FFFF}b"
  end

  test "characters next to the escaped ones stay as they are" do
    text = <<0xFDCF::utf8, 0xFDF0::utf8, 0xFFFD::utf8, 0x1FFFD::utf8, 0x2027::utf8>>
    assert sent(text) =~ "→ " <> text
  end

  test "C0 controls and DEL keep their escapes" do
    text = <<?a, 1, ?b, 0x7F, ?c, 0x1B, ?d, ?\t, ?e>>
    assert sent(text) =~ "→ a\\x01b\\x7Fc\\ed\\te"
  end

  test "bytes that aren't UTF-8 are escaped, not a crash" do
    assert sent(<<"a", 0xFF, 0x9B, "b">>) =~ "→ a\\xFF\\x9Bb"
    assert described(<<"a", 0xC3>>) == ~s("a\\xC3")
    long = <<0xFF>> <> String.duplicate("z", 400)
    assert sent(long) =~ ~r/→ \\xFFz{299}…$/
  end

  test "ordinary text is unchanged: emoji, accents and other scripts" do
    text = "Héllo 👋🏽 Привет مرحبا שלום 你好 नमस्ते €5 « » 🇳🇱"
    assert sent(text) =~ "→ #{text}"
    assert described(text) == ~s("#{text}")
  end
end
