defmodule TelixirTestSecurityMask do
  @moduledoc false

  @doc false
  @spec mask(binary()) :: binary()
  def mask(text), do: String.replace(text, "PRIVATE-AUDIT-MARKER", "[masked]")
end

defmodule Telixir.Test.SecurityRedactionTest do
  use Telixir.Test.Case,
    async: true,
    chat: "@private_bot",
    redact: &TelixirTestSecurityMask.mask/1,
    fake: []

  alias Telixir.Test.Chat
  alias Telixir.Test.Transcript

  @marker "PRIVATE-AUDIT-MARKER"

  test "case policy protects transcript, assertion reason and JSON/map export", %{chat: chat} do
    send!(chat, @marker)
    error = assert_raise ExUnit.AssertionError, fn -> assert_reply(chat, @marker, timeout: 10) end
    refute error.message =~ @marker
    assert error.message =~ "[masked]"
    refute Chat.transcript(chat) =~ @marker
    refute Chat.export_transcript(chat) =~ @marker
    assert %{events: [%{text: "[masked]"}]} = Chat.export_transcript(chat, format: :map)
  end

  test "a failure's reason is masked before it's shortened and escaped", %{chat: chat} do
    # Cut at 300 characters, or with its newline escaped, a redactor wouldn't know it.
    mask = &String.replace(&1, ~r/\+40\d{9}|SECRET\nNAME/, "[masked]")
    masked = %{chat | redact: mask}

    for text <- [String.duplicate("x", 292) <> "+40700112233", "SECRET\nNAME"] do
      message = %Telixir.Message{id: 1, chat_id: 2, text: text}
      described = Chat.describe(masked, message)
      assert described =~ "[masked"
      refute described =~ "+40"
      refute described =~ "NAME"
    end

    broken = %{chat | redact: fn _text -> raise "no" end}
    message = %Telixir.Message{id: 1, chat_id: 2, text: @marker}
    assert Chat.describe(broken, message) =~ "details omitted"
  end

  test "an export redactor adds masking and cannot remove the case policy", %{chat: chat} do
    send!(chat, @marker)
    identity = fn text -> text end
    json = Chat.export_transcript(chat, redact: identity)
    refute json =~ @marker
    assert json =~ "[masked]"
    extra = fn text -> String.replace(text, "[masked]", "[extra]") end
    assert Chat.export_transcript(chat, redact: extra) =~ "[extra]"
    assert Chat.transcript(chat) =~ "[masked]"
  end

  test "all displayed event fields and the header are masked before escaping", %{chat: chat} do
    label = %{chat | label: @marker <> "\e[31m"}
    button = Telixir.Button.callback(@marker, "hidden callback data")

    message = %Telixir.Message{
      id: 7,
      chat_id: 9,
      text: @marker,
      media: %Telixir.Document{id: 2, file_name: @marker},
      buttons: [[button]]
    }

    for event <- [
          {:sent, @marker},
          {:pressed, @marker},
          {:received, message},
          {:edited, message},
          {:sent_edit, message},
          {:answered, %Telixir.CallbackAnswer{text: @marker}}
        ],
        do: Chat.record(chat, event)

    text = Chat.transcript(label)
    refute text =~ @marker
    refute text =~ "\e"
    assert text =~ "[masked]\\e[31m"
    assert text =~ "[file [masked]]"
    assert text =~ "[buttons: [masked]]"
  end

  test "faulty redactors never expose input or exception details", %{chat: chat} do
    Chat.record(chat, {:sent, @marker})

    for redact <- [
          fn text -> raise "private exception #{text}" end,
          fn text -> throw({:private, text}) end,
          fn text -> exit({:private, text}) end,
          fn _text -> nil end
        ] do
      broken = %{chat | redact: redact}
      error = assert_raise ExUnit.AssertionError, fn -> Chat.fail!(broken, @marker) end
      refute error.message =~ @marker
      refute error.message =~ "private exception"
      assert error.message =~ "details omitted"
      exported = assert_raise ArgumentError, fn -> Chat.export_transcript(broken) end
      refute exported.message =~ @marker
      assert exported.message =~ "details omitted"
      refute Chat.diagnostic(broken, @marker) =~ @marker
    end
  end

  test "direct exports also sanitize a redactor's exception", %{chat: chat} do
    send!(chat, @marker)
    redact = fn text -> raise "leaked #{text}" end

    error =
      assert_raise ArgumentError, fn ->
        Transcript.export(@marker, [{:sent, @marker}], redact: redact)
      end

    refute error.message =~ @marker
    refute error.message =~ "leaked"
  end

  test "invalid redactor options are rejected without displaying the option value", %{
    chat: chat,
    fake: fake
  } do
    assert_raise ArgumentError, fn -> Chat.open_fake(fake, "@tester", redact: @marker) end
    assert_raise ArgumentError, fn -> Chat.export_transcript(chat, redact: @marker) end
  end

  test "optional captions, filenames and media remain readable under redaction", %{chat: chat} do
    message = %Telixir.Message{id: 1, chat_id: 2, media: %Telixir.Document{id: 3}}
    Chat.record(chat, {:received, message})
    assert Chat.transcript(chat) =~ ~s("" [file])
    photo = %{message | media: %Telixir.Photo{id: 4}}
    Chat.record(chat, {:edited, photo})
    assert Chat.transcript(chat) =~ ~s("" [photo])

    assert_raise ArgumentError, fn ->
      Transcript.format("@bot", [], redact: fn -> @marker end)
    end
  end
end
