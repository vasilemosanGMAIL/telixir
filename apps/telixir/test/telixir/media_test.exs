defmodule Telixir.MediaTest do
  use ExUnit.Case, async: true

  doctest Telixir.Button
  doctest Telixir.Photo
  doctest Telixir.Document
  doctest Telixir.Client.MediaItem

  alias Telixir.Client.Lookup
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Api
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"

  setup do
    directory = [FakeTelegram.directory_user(7, username: "listings_bot", first_name: "Bot")]

    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: 42, password: nil}},
        directory: directory,
        callback_answers: %{"template:house" => %{message: "House template", alert: true}}
      )

    name = {:media_client, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    start_supervised!({Telixir, opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    :ok = await_sync(name)
    %{client: name, fake: fake}
  end

  describe "photos and documents" do
    test "a photo from bytes, with a formatted caption", %{client: client, fake: fake} do
      caption = Telixir.Text.concat(["Living room, ", Telixir.Text.bold("3 rooms")])
      jpeg = :crypto.strong_rand_bytes(1_200_000)

      assert {:ok, %Telixir.Message{} = message} =
               Telixir.send_photo(client, "@listings_bot", {:binary, jpeg, "room.jpg"},
                 caption: caption,
                 spoiler: true
               )

      assert %Telixir.Photo{width: 1280, height: 960, spoiler?: true} = message.media
      assert message.text == caption.text
      assert message.entities == caption.entities
      assert message.chat_id == 7 and message.outgoing?

      [request] = FakeTelegram.sent(fake)
      assert %{_: :"messages.sendMedia", media: %{file: %{_: :inputFile, parts: 3}}} = request
      refute inspect(message.media) =~ "file_reference"
    end

    @tag :tmp_dir
    test "a document from a path, streamed, with progress", %{client: client, tmp_dir: dir} do
      path = Path.join(dir, "Contract.PDF")
      File.write!(path, :crypto.strong_rand_bytes(600_000))
      test = self()

      assert {:ok, %Telixir.Message{media: %Telixir.Document{} = document}} =
               Telixir.send_document(client, "@listings_bot", path,
                 caption: "**Signed**",
                 parse_mode: :markdown,
                 progress: &send(test, {:progress, &1, &2})
               )

      assert %{file_name: "Contract.PDF", mime_type: "application/pdf", size: 600_000} =
               document

      assert_received {:progress, sent, 600_000} when sent < 600_000
      assert_received {:progress, 600_000, 600_000}

      assert %Telixir.Message{} =
               Telixir.send_document!(client, "me", {:binary, "x,y\n", "export"},
                 file_name: "leads.csv",
                 mime_type: "text/csv"
               )
    end

    test "a big file uses big parts; a flood wait on a part is waited out",
         %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"upload.saveBigFilePart", [{420, "FLOOD_WAIT_1"}])
      data = :binary.copy("x", 10 * 1024 * 1024 + 1)

      assert {:ok, %Telixir.Message{media: %Telixir.Document{size: size}}} =
               Telixir.send_document(client, "me", {:binary, data, "plan.bin"})

      assert size == byte_size(data)
      [request] = FakeTelegram.sent(fake)
      assert %{media: %{file: %{_: :inputFileBig, parts: 21}}} = request
    end

    @tag :tmp_dir
    test "files that can't be sent", %{client: client, tmp_dir: dir} do
      empty = Path.join(dir, "empty.jpg")
      File.write!(empty, "")

      for file <- [Path.join(dir, "missing.jpg"), empty, dir, {:binary, "", "x.jpg"}] do
        assert {:error, %Telixir.Error{type: :file_invalid}} =
                 Telixir.send_photo(client, "me", file)
      end

      assert_raise Telixir.Error, fn -> Telixir.send_photo!(client, "me", empty) end

      assert_raise ArgumentError, fn ->
        Telixir.send_photo(client, "me", empty, link_preview: false)
      end
    end
  end

  describe "videos, voice notes, audio, streams, and sending again" do
    test "each kind goes as a document with what it is", %{client: client, fake: fake} do
      clip = {:binary, :crypto.strong_rand_bytes(3_000), "tour.mp4"}
      note = {:binary, "ogg", "note"}
      song = {:binary, "mp3", "jingle.mp3"}

      assert {:ok, %Telixir.Message{media: %Telixir.Document{duration: 42.0, width: 1280}}} =
               Telixir.send_video(client, "@listings_bot", clip,
                 duration: 42,
                 width: 1280,
                 height: 720
               )

      assert %Telixir.Message{} =
               Telixir.send_voice!(client, "@listings_bot", note, duration: 12.4)

      assert %Telixir.Message{} =
               Telixir.send_audio!(client, "@listings_bot", song, title: "Jingle")

      assert [video, voice, audio] = for(sent <- FakeTelegram.sent(fake), do: sent.media)
      assert %{mime_type: "video/mp4", spoiler: false} = video
      refute Map.get(video, :force_file)

      assert [%{_: :documentAttributeVideo, duration: 42.0, w: 1280, h: 720} = attribute, _name] =
               video.attributes

      assert attribute.supports_streaming

      assert %{mime_type: "audio/ogg", attributes: [%{voice: true, duration: 12}, _name]} = voice

      assert %{mime_type: "audio/mpeg", attributes: [%{title: "Jingle"} = tags, _name]} = audio
      assert tags.performer == nil
    end

    test "a stream of any chunks is cut into parts; a wrong size fails",
         %{client: client, fake: fake} do
      data = :crypto.strong_rand_bytes(1_100_000)
      chunks = for <<chunk::binary-size(1_000) <- data>>, do: chunk
      progress = fn sent, total -> send(self(), {:progress, sent, total}) end
      file = {:stream, chunks, "plan.pdf", byte_size(data)}

      assert {:ok,
              %Telixir.Message{media: %Telixir.Document{file_name: "plan.pdf", size: 1_100_000}}} =
               Telixir.send_document(client, "@listings_bot", file, progress: progress)

      assert [%{media: %{file: %{parts: 3}}}] = FakeTelegram.sent(fake)
      assert_received {:progress, 1_100_000, 1_100_000}

      short = {:stream, Stream.take(chunks, 10), "plan.pdf", byte_size(data)}

      assert {:error, %Telixir.Error{type: :file_invalid, message: "got 10000 bytes" <> _rest}} =
               Telixir.send_document(client, "@listings_bot", short)

      assert {:error, %Telixir.Error{type: :file_invalid}} =
               Telixir.send_document(client, "@listings_bot", {:stream, [], "empty.txt", 0})
    end

    test "a received photo or document goes again by its id, with nothing uploaded",
         %{client: client, fake: fake} do
      photo = Telixir.send_photo!(client, "@listings_bot", {:binary, "jpeg", "room.jpg"})
      doc = Telixir.send_document!(client, "@listings_bot", {:binary, "pdf", "plan.pdf"})
      parts = saved_parts(fake)

      assert {:ok, %Telixir.Message{media: %Telixir.Photo{}}} =
               Telixir.send_photo(client, "me", photo)

      assert {:ok, %Telixir.Message{media: %Telixir.Document{}}} =
               Telixir.send_document(client, "me", doc.media)

      assert {:ok, [_one, _two]} =
               Telixir.send_album(client, "me", [photo, {:photo, photo.media}], caption: "Again")

      assert saved_parts(fake) == parts

      assert [_photo, _doc, again, again_doc, album] = FakeTelegram.sent(fake)
      assert [%{media: %{_: :inputMediaPhoto}}, _second] = album.multi_media
      assert %{_: :inputMediaPhoto, id: %{_: :inputPhoto, access_hash: 77}} = again.media
      assert %{_: :inputMediaDocument, id: %{_: :inputDocument}} = again_doc.media

      assert_raise ArgumentError, ~r/has no photo or document/, fn ->
        Telixir.send_photo(client, "me", %Telixir.Message{id: 1, chat_id: 7})
      end

      assert_raise ArgumentError,
                   ~r/can only send again a Telixir.Photo or Telixir.Document/,
                   fn ->
                     Telixir.send_photo(client, "me", %Telixir.Contact{
                       phone: "+1",
                       first_name: "Ana"
                     })
                   end
    end

    test "something already sent goes again only as what it is", %{client: client} do
      photo = Telixir.send_photo!(client, "me", {:binary, "jpeg", "room.jpg"})
      document = Telixir.send_document!(client, "me", {:binary, "pdf", "plan.pdf"})

      assert_raise ArgumentError,
                   ~r/Telixir.Photo can only be sent again as a photo, not as video/,
                   fn ->
                     Telixir.send_video(client, "me", photo)
                   end

      assert_raise ArgumentError, ~r/Telixir.Document can't be sent again as a photo/, fn ->
        Telixir.send_photo(client, "me", document.media)
      end

      # A video, voice note or audio file is a document: any of them goes again as one.
      assert {:ok, %Telixir.Message{media: %Telixir.Document{}}} =
               Telixir.send_video(client, "me", document)
    end

    test "an option the kind of file doesn't take raises", %{client: client} do
      file = {:binary, "pdf", "plan.pdf"}

      assert_raise ArgumentError, ~r/unknown keys \[:spoiler\]/, fn ->
        Telixir.send_document(client, "me", file, spoiler: true)
      end

      assert_raise ArgumentError, ~r/unknown keys \[:file_name\]/, fn ->
        Telixir.send_photo(client, "me", {:binary, "jpeg", "a.jpg"}, file_name: "b.jpg")
      end

      assert_raise ArgumentError, ~r/unknown keys \[:title\]/, fn ->
        Telixir.send_voice(client, "me", {:binary, "ogg", "a.ogg"}, title: "Note")
      end
    end
  end

  describe "limits and lookups" do
    test "a photo over 10 MB is refused before anything is uploaded", %{
      client: client,
      fake: fake
    } do
      big = {:binary, :binary.copy("x", 10 * 1024 * 1024 + 1), "huge.jpg"}

      assert {:error, %Telixir.Error{type: :file_invalid, message: message}} =
               Telixir.send_photo(client, "me", big)

      assert message =~ "over 10 MB"
      refute :"upload.saveFilePart" in FakeTelegram.calls(fake.state)
      refute :"upload.saveBigFilePart" in FakeTelegram.calls(fake.state)
    end

    test "an album reports one running total", %{client: client} do
      test = self()
      files = for i <- 1..3, do: {:binary, :crypto.strong_rand_bytes(600_000), "#{i}.jpg"}

      assert {:ok, [_one, _two, _three]} =
               Telixir.send_album(client, "me", files, progress: &send(test, {:progress, &1, &2}))

      reports = collect_progress([])
      assert Enum.all?(reports, fn {_sent, total} -> total == 1_800_000 end)
      assert {1_800_000, 1_800_000} in reports
    end

    test "positions and peers that can't be" do
      rows = [[%Telixir.Button{text: "A", type: :text, row: 0, column: 0}]]
      assert Telixir.Button.find(rows, {-1, 0}) == nil
      assert Telixir.Button.find(rows, {0, -1}) == nil
      assert Telixir.Peer.parse("123456789") == :error
      assert Telixir.Peer.parse("t.me/123") == :error
      assert Telixir.Peer.parse("@a_b_c") == {:username, "a_b_c"}
    end

    test "a min user's or channel's hash isn't kept" do
      user = Defaults.object(:user, id: 7, access_hash: 70, min: true)
      assert %Telixir.User{access_hash: nil} = Telixir.User.from_tl(user)

      channel =
        Defaults.object(:channel, id: 5, access_hash: 50, min: true, title: "Big")

      assert %Telixir.Chat{access_hash: nil} = Telixir.Chat.from_tl(channel)
    end
  end

  describe "albums" do
    test "photos arrive grouped, the caption on the first", %{client: client, fake: fake} do
      files = for i <- 1..3, do: {:binary, :crypto.strong_rand_bytes(1000 + i), "#{i}.jpg"}

      assert {:ok, [first, second, third]} =
               Telixir.send_album(client, "@listings_bot", files,
                 caption: "3 rooms",
                 silent: true
               )

      assert first.album_id != nil
      assert second.album_id == first.album_id and third.album_id == first.album_id
      assert {first.text, second.text} == {"3 rooms", ""}
      assert Enum.all?([first, second, third], &match?(%Telixir.Photo{}, &1.media))

      calls = FakeTelegram.calls(fake.state)
      assert Enum.count(calls, &(&1 == :"messages.uploadMedia")) == 3
      assert [%{_: :"messages.sendMultiMedia", silent: true}] = FakeTelegram.sent(fake)
    end

    test "documents, and the size limits", %{client: client} do
      docs = [{:document, {:binary, "a", "a.txt"}}, {:document, {:binary, "b", "b.txt"}}]
      assert [%{media: %Telixir.Document{}}, _second] = Telixir.send_album!(client, "me", docs)

      assert_raise ArgumentError, ~r/2 to 10 files, got 1/, fn ->
        Telixir.send_album(client, "me", [{:binary, "a", "a.jpg"}])
      end
    end

    test "10 files are an album, 11 aren't", %{client: client} do
      files = for i <- 1..11, do: {:binary, "photo #{i}", "#{i}.jpg"}
      ten = Enum.take(files, 10)

      assert {:ok, messages} = Telixir.send_album(client, "me", ten)
      assert length(messages) == 10

      assert_raise ArgumentError, ~r/2 to 10 files, got 11/, fn ->
        Telixir.send_album(client, "me", files)
      end
    end

    test "a photo already sent and a video, with progress", %{client: client, fake: fake} do
      test = self()
      photo = Telixir.send_photo!(client, "me", {:binary, "jpeg", "room.jpg"})
      data = :crypto.strong_rand_bytes(3_000)
      video = {:video, {:binary, data, "a.mp4"}}
      progress = &send(test, {:progress, &1, &2})

      assert {:ok, [first, second]} =
               Telixir.send_album(client, "me", [photo, video], progress: progress)

      assert %Telixir.Photo{} = first.media
      assert %Telixir.Document{mime_type: "video/mp4"} = second.media

      requests = FakeTelegram.requests(fake)
      uploaded = for {:"messages.uploadMedia", request} <- requests, do: request
      assert [%{media: %{attributes: [%{_: :documentAttributeVideo}, _name]}}] = uploaded

      reports = collect_progress([])
      total = byte_size(data)
      assert reports != []
      assert Enum.all?(reports, fn {_sent, all} -> all == total end)
      assert {total, total} in reports
    end

    @tag :tmp_dir
    test "a missing file in an album", %{client: client, fake: fake, tmp_dir: dir} do
      missing = {:photo, Path.join(dir, "missing.jpg")}

      assert {:error, %Telixir.Error{type: :file_invalid}} =
               Telixir.send_album(client, "me", [missing, {:binary, "a", "a.jpg"}])

      assert FakeTelegram.sent(fake) == []
    end

    test "an item with an unknown tag raises, in the caller", %{client: client} do
      items = [{:audio, {:binary, "mp3", "a.mp3"}}, {:binary, "jpeg", "b.jpg"}]

      for opts <- [[], [progress: fn _sent, _total -> :ok end]] do
        assert_raise ArgumentError, ~r/an album item is a file.*:audio/, fn ->
          Telixir.send_album(client, "me", items, opts)
        end
      end
    end

    test "each item takes its own options", %{client: client, fake: fake} do
      items = [
        {:document, {:binary, "a", "a.pdf"}, file_name: "Ground floor.pdf"},
        {:document, {:binary, "b", "b.bin"}, mime_type: "text/plain"}
      ]

      assert {:ok, [_first, _second]} = Telixir.send_album(client, "me", items)

      requests = FakeTelegram.requests(fake)
      uploaded = for {:"messages.uploadMedia", request} <- requests, do: request.media
      # Uploaded two at a time: in either order.
      types = Map.new(uploaded, &file_type/1)
      assert types == %{"Ground floor.pdf" => "application/pdf", "b.bin" => "text/plain"}
    end

    test "an album's spoiler hides its videos, not its documents", %{client: client, fake: fake} do
      items = [
        {:video, {:binary, "mp4", "a.mp4"}, duration: 3},
        {:document, {:binary, "pdf", "b.pdf"}}
      ]

      assert {:ok, [_video, _document]} = Telixir.send_album(client, "me", items, spoiler: true)

      assert [album] = FakeTelegram.sent(fake)
      assert [%{media: video}, %{media: document}] = album.multi_media
      assert %{_: :inputMediaDocument, spoiler: true} = video
      assert %{_: :inputMediaDocument, spoiler: false} = document
    end

    test "per-file options on the album, and wrong items, raise before any upload",
         %{client: client, fake: fake} do
      files = [{:binary, "a", "a.pdf"}, {:binary, "b", "b.pdf"}]

      assert_raise ArgumentError, ~r/:file_name is set on each album item/, fn ->
        Telixir.send_album(client, "me", files, file_name: "x.pdf")
      end

      assert_raise ArgumentError, ~r/unknown keys \[:file_name\]/, fn ->
        Telixir.send_album(client, "me", [
          {:photo, {:binary, "a", "a.jpg"}, file_name: "b"} | files
        ])
      end

      assert_raise ArgumentError, ~r/has no photo or document/, fn ->
        Telixir.send_album(client, "me", [%Telixir.Message{id: 1, chat_id: 7} | files])
      end

      requests = FakeTelegram.requests(fake)
      refute Enum.any?(requests, &upload?/1)
    end

    test "an album fails when uploadMedia fails; nothing is sent", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"messages.uploadMedia", [{400, "MEDIA_INVALID"}])
      files = [{:binary, "a", "a.jpg"}, {:binary, "b", "b.jpg"}]

      assert {:error, %Telixir.Error{code: 400, message: "MEDIA_INVALID"}} =
               Telixir.send_album(client, "me", files)

      assert FakeTelegram.sent(fake) == []
    end
  end

  describe "upload failures" do
    test "an error saving a part fails the send, nothing is sent", %{client: client, fake: fake} do
      FakeTelegram.fail(fake.state, :"upload.saveFilePart", [{400, "FILE_PART_INVALID"}])
      data = :crypto.strong_rand_bytes(1_100_000)

      assert {:error, %Telixir.Error{code: 400, message: "FILE_PART_INVALID"}} =
               Telixir.send_document(client, "me", {:binary, data, "a.pdf"})

      assert FakeTelegram.sent(fake) == []
    end

    test "a stream longer than its size fails at the first part past it, nothing is sent",
         %{client: client, fake: fake} do
      one_more = {:stream, [:binary.copy("x", 101)], "a.txt", 100}

      assert {:error, %Telixir.Error{type: :file_invalid, message: message}} =
               Telixir.send_document(client, "me", one_more)

      assert message == "got more than the 100 bytes expected"
      assert saved_parts(fake) == 0

      chunk = :binary.copy("x", 100_000)
      chunks = List.duplicate(chunk, 30)
      long = {:stream, chunks, "plan.pdf", 1_100_000}

      assert {:error, %Telixir.Error{type: :file_invalid, message: "got more than" <> _rest}} =
               Telixir.send_document(client, "me", long)

      # The two whole parts before it may go; the third, past the size, doesn't.
      assert saved_parts(fake) <= 2
      assert FakeTelegram.sent(fake) == []
    end

    test "a file over 2,000 MB is refused before any part", %{client: client, fake: fake} do
      huge = {:stream, [], "big.bin", 4_000 * 524_288 + 1}

      assert {:error, %Telixir.Error{type: :file_invalid, message: message}} =
               Telixir.send_document(client, "me", huge)

      assert message =~ "over 2,000 MB"
      calls = FakeTelegram.calls(fake.state)
      refute :"upload.saveFilePart" in calls
      refute :"upload.saveBigFilePart" in calls
    end

    test "uploads go on the home DC's media session", %{client: client} do
      data = :crypto.strong_rand_bytes(600_000)

      assert {:ok, %Telixir.Message{}} =
               Telixir.send_document(client, "me", {:binary, data, "a.pdf"})

      sent = sent_methods()
      part_sessions = for {session, :"upload.saveFilePart", _quiet?} <- sent, do: session
      [media] = Enum.uniq(part_sessions)
      send_sessions = for {session, :"messages.sendMedia", _quiet?} <- sent, do: session
      assert [main] = Enum.uniq(send_sessions)
      assert main != media
      assert Enum.any?(sent, &match?({^media, _method, true}, &1))
    end

    test "a -404 on the home DC's media session keeps the login's key: uploads go on",
         %{client: client, fake: fake} do
      data = :crypto.strong_rand_bytes(1_000)
      assert {:ok, _first} = Telixir.send_document(client, "me", {:binary, data, "a.pdf"})
      {:ok, pid, _entry} = Lookup.lookup(client)
      keys = :sys.get_state(pid).data.auth_keys

      # Anyone on the path can send a -404: it must not swap the home key for one that
      # isn't logged in (Telegram would then refuse every upload).
      FakeTelegram.fail(fake.state, :"upload.saveFilePart", [{:transport, -404}])
      _forged = Telixir.send_document(client, "me", {:binary, data, "b.pdf"})

      assert {:ok, %Telixir.Message{}} =
               Telixir.send_document(client, "me", {:binary, data, "c.pdf"})

      assert :sys.get_state(pid).data.auth_keys == keys
    end

    test "a photo sent again with an expired file reference gets that error",
         %{client: client, fake: fake} do
      photo = Telixir.send_photo!(client, "me", {:binary, "jpeg", "room.jpg"})
      FakeTelegram.fail(fake.state, :"messages.sendMedia", [{400, "FILE_REFERENCE_EXPIRED"}])

      assert {:error, %Telixir.Error{code: 400, message: "FILE_REFERENCE_EXPIRED"}} =
               Telixir.send_photo(client, "me", photo)
    end
  end

  describe "videos and audio: types and options" do
    test "MIME types when the name doesn't say", %{client: client, fake: fake} do
      bytes = :crypto.strong_rand_bytes(1_000)

      assert {:ok, _clip} = Telixir.send_video(client, "me", {:binary, bytes, "clip"})
      assert {:ok, _track} = Telixir.send_audio(client, "me", {:binary, bytes, "track"})
      assert {:ok, _tour} = Telixir.send_video(client, "me", {:binary, bytes, "tour.mov"})

      types = for sent <- FakeTelegram.sent(fake), do: sent.media.mime_type
      assert types == ["video/mp4", "audio/mpeg", "video/quicktime"]
    end

    test "supports_streaming: false, spoiler, and mime_type: and file_name: overrides",
         %{client: client, fake: fake} do
      clip = {:binary, :crypto.strong_rand_bytes(1_000), "clip.mp4"}

      assert {:ok, %Telixir.Message{media: %Telixir.Document{} = document}} =
               Telixir.send_video(client, "me", clip,
                 supports_streaming: false,
                 spoiler: true,
                 mime_type: "video/webm",
                 file_name: "tour.webm"
               )

      assert %{file_name: "tour.webm", mime_type: "video/webm"} = document
      assert [%{media: media}] = FakeTelegram.sent(fake)
      assert %{spoiler: true, mime_type: "video/webm"} = media

      assert [%{_: :documentAttributeVideo, supports_streaming: false}, name] = media.attributes
      assert name == %{_: :documentAttributeFilename, file_name: "tour.webm"}
    end
  end

  describe "buttons" do
    test "a bot's inline buttons: callback, URL, and what can't be pressed",
         %{client: client, fake: fake} do
      markup = %{
        _: :replyInlineMarkup,
        rows: [
          row([
            inline("House", %{_: :inlineButtonTypeCallback, data: "template:house"}),
            inline("Site", %{_: :inlineButtonTypeUrl, url: "https://example.com"})
          ]),
          row([inline("Play", %{_: :inlineButtonTypeGame})])
        ]
      }

      {:ok, {message, answers}} =
        Telixir.conversation(client, "@listings_bot", fn conv ->
          FakeTelegram.incoming(fake, 7, "Choose a type", reply_markup: markup)
          message = Telixir.Conversation.get_response!(conv)
          {message, [Telixir.click(message, "House"), Telixir.click!(message, {0, 1})]}
        end)

      assert [
               [%Telixir.Button{type: :callback, row: 0, column: 0}, %{type: :url}],
               [%{type: :game}]
             ] =
               message.buttons

      assert [{:ok, %Telixir.CallbackAnswer{text: "House template", alert?: true}}, url] = answers
      assert url == %Telixir.CallbackAnswer{url: "https://example.com"}

      first = Telixir.Button.find(message.buttons, {0, 0})
      assert {:ok, %Telixir.CallbackAnswer{}} = Telixir.click(message, first)

      assert {:error, %Telixir.Error{type: :button_unsupported}} = Telixir.click(message, "Play")

      assert {:error, %Telixir.Error{type: :button_not_found, message: text}} =
               Telixir.click(message, "Flat")

      assert text =~ ~s(has ["House", "Site", "Play"])
      assert {:error, %Telixir.Error{type: :button_not_found}} = Telixir.click(message, {3, 0})
    end

    test "a reply-keyboard button sends its label", %{client: client, fake: fake} do
      markup = %{
        _: :replyKeyboardMarkup,
        rows: [
          %{
            _: :keyboardButtonRow,
            buttons: [%{_: :keyboardButton, text: "Yes", type: %{_: :buttonTypeDefault}}]
          }
        ]
      }

      {:ok, message} =
        Telixir.conversation(client, "@listings_bot", fn conv ->
          FakeTelegram.incoming(fake, 7, "Publish?", reply_markup: markup)
          Telixir.Conversation.get_response!(conv)
        end)

      assert [[%Telixir.Button{type: :text, inline?: false}]] = message.buttons
      assert {:ok, %Telixir.Message{text: "Yes", chat_id: 7}} = Telixir.click(message, "Yes")
      assert [%{message: "Yes"}] = FakeTelegram.sent(fake)

      assert {:error, %Telixir.Error{type: :button_not_found, message: text}} =
               Telixir.click(%{message | buttons: []}, "Yes")

      assert text =~ "it has none"
    end
  end

  describe "editing" do
    test "a message's text, formatted", %{client: client} do
      {:ok, message} = Telixir.send_message(client, "me", "Viewing at 15:00")

      assert {:ok, %Telixir.Message{} = edited} =
               Telixir.edit_message(message, "Viewing at **16:00**",
                 parse_mode: :markdown,
                 link_preview: false
               )

      assert edited.id == message.id
      assert edited.text == "Viewing at 16:00"
      assert [%Telixir.Entity{type: :bold}] = edited.entities
      assert edited.edit_date != nil
      assert %Telixir.Message{} = Telixir.edit_message!(edited, Telixir.Text.italic("cancelled"))
      # In Saved Messages the chat is your own id, which the peer cache never holds.
      assert {:ok, %Telixir.Message{chat_id: 42}} = Telixir.reply(message, "noted")
    end
  end

  defp file_type(%{attributes: [%{file_name: name}], mime_type: type}), do: {name, type}

  defp upload?({method, _request}),
    do: method in [:"upload.saveFilePart", :"upload.saveBigFilePart", :"messages.uploadMedia"]

  defp collect_progress(acc) do
    receive do
      {:progress, sent, total} -> collect_progress([{sent, total} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp row(buttons), do: %{_: :keyboardInlineButtonRow, buttons: buttons}
  defp inline(text, type), do: %{_: :keyboardInlineButton, text: text, type: type}

  defp await_sync(name, attempts \\ 200) do
    [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, name})

    cond do
      :sys.get_state(engine).sync != nil -> :ok
      attempts == 0 -> flunk("the updates engine never synced")
      true -> Process.sleep(10) && await_sync(name, attempts - 1)
    end
  end

  defp saved_parts(fake) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == :"upload.saveFilePart"))
  end

  # The requests the client sent so far, from the fake DC's reports, as {session id, method,
  # whether it opens a connection that takes no updates}.
  defp sent_methods(acc \\ []) do
    receive do
      {:fake_dc, %{session_id: session, body: body}} ->
        decoded = Api.decode(body)
        sent = add_sent(decoded, session, acc)
        sent_methods(sent)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp add_sent({:ok, request}, session, acc),
    do: [{session, method(request), quiet?(request)} | acc]

  defp add_sent({:error, _container}, _session, acc), do: acc

  defp quiet?(%{
         _: :invokeWithLayer,
         query: %{_: :initConnection, query: %{_: :invokeWithoutUpdates}}
       }),
       do: true

  defp quiet?(_request), do: false

  # The method inside a request's wrappers.
  defp method(%{_: wrapper, query: query})
       when wrapper in [:invokeWithLayer, :initConnection, :invokeWithoutUpdates],
       do: method(query)

  defp method(%{_: name}), do: name
end
