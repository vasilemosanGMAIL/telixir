defmodule Telixir.Test.Transcript.Text do
  @moduledoc false

  @escapes %{?\t => "\\t", ?\n => "\\n", ?\r => "\\r", ?\e => "\\e"}

  # What the transcript escapes beyond ASCII controls: C1 controls, bidirectional formatting
  # characters, line and paragraph separators, and noncharacters (U+FDD0-U+FDEF, and the last
  # two code points of each plane).
  defguardp escaped?(char)
            when char < 0x20 or char in 0x7F..0x9F or char == 0x061C or
                   char in 0x200E..0x200F or char in 0x2028..0x202E or char in 0x2066..0x2069 or
                   char in 0xFDD0..0xFDEF or rem(char, 0x10000) in [0xFFFE, 0xFFFF]

  @doc false
  @spec redact(binary(), (binary() -> binary()) | nil) :: binary()
  def redact(text, nil), do: text

  def redact(text, fun) when is_function(fun, 1) do
    case invoke_redactor(fun, text) do
      {:ok, redacted} -> redacted
      :error -> raise ArgumentError, "transcript redactor failed; details omitted"
    end
  end

  def redact(_text, _invalid),
    do: raise(ArgumentError, "redact must be an arity-one function returning a string")

  defp invoke_redactor(fun, text) do
    case fun.(text) do
      redacted when is_binary(redacted) -> {:ok, redacted}
      _other -> :error
    end
  rescue
    _error -> :error
  catch
    _kind, _reason -> :error
  end

  @doc false
  @spec diagnostic(binary(), (binary() -> binary()) | nil) :: String.t()
  def diagnostic(text, redact) do
    text
    |> redact(redact)
    |> printable()
  rescue
    _error -> "Telixir.Test diagnostic redaction failed; details omitted"
  catch
    _kind, _reason -> "Telixir.Test diagnostic redaction failed; details omitted"
  end

  @doc false
  @spec shorten(binary()) :: binary()
  def shorten(text) when byte_size(text) > 300, do: String.slice(text, 0, 300) <> "…"
  def shorten(text), do: text

  @doc false
  @spec summary(binary()) :: String.t()
  def summary(text) do
    text
    |> shorten()
    |> quoted()
  end

  # inspect/1 escapes the common control characters but shows a string with others (\x01)
  # or invalid UTF-8 as a list of bytes. Its output is scanned too, in case it keeps a
  # format character as it is.
  @doc false
  @spec quoted(binary()) :: String.t()
  def quoted(text) do
    case inspect(text) do
      "<<" <> _bytes -> ~s("#{printable(text)}")
      quoted -> printable(quoted)
    end
  end

  # One scan escapes C0 controls and DEL (as before), the rest of escaped?/1 (bidirectional
  # characters reorder what a terminal shows) as a u-escape, and
  # bytes that aren't UTF-8 as an x-escape: neither a terminal nor an XML report sees them
  # raw. Kept runs are copied as sub-binaries of `text`; `start` and `length` mark the one
  # not copied yet.
  @doc false
  @spec printable(binary()) :: String.t()
  def printable(text), do: printable(text, text, 0, 0, [])

  defp printable(<<char::utf8, rest::binary>>, text, start, length, acc) when escaped?(char) do
    size = byte_size(<<char::utf8>>)
    escaped = escape(char)
    copied = flush(acc, text, start, length)
    printable(rest, text, start + length + size, 0, [copied, escaped])
  end

  defp printable(<<char::utf8, rest::binary>>, text, start, length, acc) do
    size = byte_size(<<char::utf8>>)
    printable(rest, text, start, length + size, acc)
  end

  defp printable(<<byte, rest::binary>>, text, start, length, acc) do
    escaped = hex_byte(byte)
    copied = flush(acc, text, start, length)
    printable(rest, text, start + length + 1, 0, [copied, escaped])
  end

  defp printable(<<>>, text, start, length, acc) do
    copied = flush(acc, text, start, length)
    IO.iodata_to_binary(copied)
  end

  defp flush(acc, text, start, length), do: [acc, binary_part(text, start, length)]

  defp escape(char) when char < 0x80,
    do: Map.get_lazy(@escapes, char, fn -> hex_byte(char) end)

  # Four hex digits below U+10000; the noncharacters above it in braces, as Elixir writes them.
  defp escape(char) when char <= 0xFFFF, do: "\\u" <> Base.encode16(<<char::16>>)
  defp escape(char), do: "\\u{" <> :erlang.integer_to_binary(char, 16) <> "}"

  defp hex_byte(byte), do: "\\x" <> Base.encode16(<<byte>>)
end
