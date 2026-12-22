defmodule Telixir.Test.TranscriptExportTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Transcript

  test "JSON and map exports preserve order, kinds, ids and selected metadata" do
    message = %Telixir.Message{id: 7, chat_id: 9, text: "Reply", media: %Telixir.Photo{id: 11}}
    button = Telixir.Button.callback("Choose", "private callback payload")
    with_buttons = %{message | buttons: [[button]]}
    answer = %Telixir.CallbackAnswer{text: "Saved"}

    events = [
      {:sent, "Hi"},
      {:received, with_buttons},
      {:pressed, "Choose"},
      {:answered, answer},
      {:edited, %{message | text: "Bot edit"}},
      {:sent_edit, %{message | text: "User edit"}}
    ]

    data = Transcript.export("@bot", events, format: :map)
    assert data.version == 1
    assert data.chat == "@bot"

    assert Enum.map(data.events, & &1.type) == [
             "sent",
             "received",
             "pressed",
             "answered",
             "edited",
             "sent_edit"
           ]

    assert %{message_id: 7, media: %{type: "photo"}, buttons: ["Choose"]} =
             Enum.at(data.events, 1)

    json = Transcript.export("@bot", events)
    decoded = JSON.decode!(json)
    assert decoded["version"] == 1
    assert Enum.at(decoded["events"], 5)["text"] == "User edit"
  end

  test "raw objects, client state, access hashes and callback payloads never get serialized" do
    button = Telixir.Button.callback("Choose", "hidden-payload")

    message = %Telixir.Message{
      id: 1,
      chat_id: 2,
      text: "Safe",
      client: {:private_client, "hidden-session"},
      raw: %{api_hash: "hidden-api-hash", session: "hidden-session"},
      media: %Telixir.Document{id: 7, file_name: "plan.pdf", raw: %{access_hash: 123_987}},
      buttons: [[button]]
    }

    json = Transcript.export("@bot", [{:received, message}])
    refute json =~ "hidden"
    refute json =~ "123987"
    refute json =~ "access_hash"
    refute json =~ "client"

    assert %{"media" => %{"type" => "document", "file_name" => "plan.pdf"}} =
             hd(JSON.decode!(json)["events"])
  end

  test "redaction precedes truncation and escaping on all text fields" do
    sensitive = "secret"
    redact = fn text -> String.replace(text, sensitive, "[masked]") end
    button = Telixir.Button.callback("secret button", "not-exported")

    message = %Telixir.Message{
      id: 1,
      chat_id: 2,
      text: String.duplicate("x", 299) <> "secret",
      media: %Telixir.Document{id: 3, file_name: "secret.pdf"},
      buttons: [[button]]
    }

    events = [
      {:sent, "secret"},
      {:received, message},
      {:answered, %Telixir.CallbackAnswer{text: "secret answer"}},
      {:pressed, "secret button"},
      {:edited, %{message | text: "secret edit"}},
      {:sent_edit, %{message | text: "secret own edit"}}
    ]

    data = Transcript.export("secret", events, format: :map, redact: redact)
    assert data.chat == "[masked]"
    assert hd(data.events).text == "[masked]"
    received = Enum.at(data.events, 1)
    assert received.text == String.duplicate("x", 299) <> "[…"
    assert received.media.file_name == "[masked].pdf"
    assert received.buttons == ["[masked] button"]
    assert Enum.at(data.events, 2).text == "[masked] answer"
    assert Enum.at(data.events, 3).text == "[masked] button"
    assert Enum.at(data.events, 4).text == "[masked] edit"
    assert Enum.at(data.events, 5).text == "[masked] own edit"
    json = Transcript.export("secret", events, redact: redact)
    refute json =~ "secret"
    assert %{"chat" => "[masked]"} = JSON.decode!(json)
  end

  test "hostile text, filenames and labels are safe strings, including invalid UTF-8" do
    text = <<"a", 0xFF, 0x202E::utf8, 1>>
    file = %Telixir.Document{id: 3, file_name: "a\n.pdf"}
    message = %Telixir.Message{id: 1, chat_id: 2, text: text, media: file}
    data = Transcript.export(text, [{:received, message}], format: :map)
    assert data.chat == "a\\xFF\\u202E\\x01"
    assert hd(data.events).text == data.chat
    assert hd(data.events).media.file_name == "a\\n.pdf"
    assert is_binary(Transcript.export(text, [{:received, message}]))
  end

  test "empty, unsupported media, nil caption and invalid options are explicit" do
    assert %{events: []} = Transcript.export("@bot", [], format: :map)
    message = %Telixir.Message{id: 1, chat_id: 2, media: %{_: :messageMediaGeo}}
    events = [{:received, message}]
    data = Transcript.export("@bot", events, format: :map)
    assert [%{text: "", media: %{type: "other"}}] = data.events

    for opts <- [[format: :xml], [redact: nil], [redact: fn _text -> nil end], [typo: true]] do
      assert_raise ArgumentError, fn -> Transcript.export("@bot", [], opts) end
    end
  end
end
