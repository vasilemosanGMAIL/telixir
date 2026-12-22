defmodule Telixir.DocumentTest do
  use ExUnit.Case, async: true

  test "an audio file's duration is kept; an attribute it doesn't know is ignored" do
    document = %{
      _: :document,
      id: 9,
      date: 1_700_000_000,
      mime_type: "audio/mpeg",
      size: 4_096,
      attributes: [
        %{_: :documentAttributeAudio, duration: 185, title: "Jingle"},
        %{_: :documentAttributeSticker, alt: "x"},
        %{_: :documentAttributeFilename, file_name: "jingle.mp3"}
      ]
    }

    assert %Telixir.Document{} =
             audio = Telixir.Document.from_tl(%{_: :messageMediaDocument, document: document})

    assert %{id: 9, file_name: "jingle.mp3", mime_type: "audio/mpeg", duration: 185} = audio
    assert {audio.width, audio.height, audio.spoiler?} == {nil, nil, false}
    assert audio.date == DateTime.from_unix!(1_700_000_000)
  end

  test "a media without a document is nil" do
    assert Telixir.Document.from_tl(%{_: :messageMediaDocument, document: nil}) == nil
    assert Telixir.Document.from_tl(%{_: :messageMediaEmpty}) == nil
  end
end
