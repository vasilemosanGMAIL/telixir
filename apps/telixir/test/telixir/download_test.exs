defmodule Telixir.DownloadTest do
  # Downloads against two fake DCs over TCP: the account's home (DC 2) and a DC that stores
  # files (DC 4), each with its own session, auth key and imported login.
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Lookup
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Api
  alias Telixir.TL.Defaults

  @moduletag :tmp_dir

  @phone "+99966 2 1234"
  @account %{@phone => %{id: 42, password: nil}}
  @part 512 * 1024

  describe "a document on another DC" do
    test "comes back whole, with one imported login for every download there" do
      data = :crypto.strong_rand_bytes(1_300_000)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      doc = document(77, byte_size(data), dc: 4)

      assert Telixir.download_media(client, doc) == {:ok, data}
      assert Telixir.download_media!(client, doc, to: :binary) == data
      assert FakeTelegram.imports(files) == 1
    end

    test "to a path: written through PATH.part, renamed once complete, with progress", %{
      tmp_dir: dir
    } do
      data = :crypto.strong_rand_bytes(3 * @part + 1)
      %{client: client} = setup_dcs(files: %{{:document, 77} => data})
      path = Path.join(dir, "tour.mp4")
      test = self()
      progress = fn got, total -> send(test, {:progress, got, total}) end

      assert Telixir.download_media(client, document(77, byte_size(data), dc: 4),
               to: path,
               progress: progress
             ) == {:ok, path}

      assert File.read!(path) == data
      refute File.exists?(path <> ".part")
      assert_owner_only(path)

      reports =
        for _part <- 1..4 do
          assert_receive {:progress, got, total}
          {got, total}
        end

      assert reports == [
               {@part, 3 * @part + 1},
               {2 * @part, 3 * @part + 1},
               {3 * @part, 3 * @part + 1},
               {3 * @part + 1, 3 * @part + 1}
             ]
    end

    test "as a stream: nothing is asked before it's read, then the parts in order" do
      data = :crypto.strong_rand_bytes(2 * @part + 100)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})

      assert {:ok, stream} =
               Telixir.download_media(client, document(77, byte_size(data), dc: 4), to: :stream)

      refute :"upload.getFile" in FakeTelegram.calls(files.state)
      parts = Enum.to_list(stream)
      assert Enum.map(parts, &byte_size/1) == [@part, @part, 100]
      assert IO.iodata_to_binary(parts) == data
    end

    test "a login the DC no longer has (a new key) is imported again" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      doc = document(77, 1_000, dc: 4)

      assert {:ok, ^data} = Telixir.download_media(client, doc)
      :ok = FakeTelegram.forget_login(files)
      assert {:ok, ^data} = Telixir.download_media(client, doc)
      assert FakeTelegram.imports(files) == 2
    end

    test "three server errors in a row: the third is the error" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      FakeTelegram.fail(files.state, :"upload.getFile", List.duplicate({500, "INTERNAL"}, 3))

      assert {:error, %Telixir.Error{code: 500}} =
               Telixir.download_media(client, document(77, 1_000, dc: 4))

      calls = FakeTelegram.calls(files.state)
      assert Enum.count(calls, &(&1 == :"upload.getFile")) == 3
      assert Telixir.download_media(client, document(77, 1_000, dc: 4)) == {:ok, data}
    end

    test "a server error on the file DC is retried, a missing file is not" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      FakeTelegram.fail(files.state, :"upload.getFile", [{500, "INTERNAL"}])

      assert {:ok, ^data} = Telixir.download_media(client, document(77, 1_000, dc: 4))

      assert {:error, %Telixir.Error{type: :location_invalid}} =
               Telixir.download_media(client, document(78, 1_000, dc: 4))
    end
  end

  describe "DC sessions" do
    test "the file DC's key is saved; a logout ends the login there and deletes the key" do
      data = :crypto.strong_rand_bytes(1_000)
      agent = start_supervised!(%{id: :storage, start: {Telixir.Storage.Memory, :start_link, []}})

      %{client: client, files: files} =
        setup_dcs(
          files: %{{:document, 77} => data},
          storage: {Telixir.Storage.Memory, agent: agent}
        )

      doc = document(77, 1_000, dc: 4)
      assert {:ok, ^data} = Telixir.download_media(client, doc)
      # The download answers its caller directly: the client may still be saving the key. Its
      # answer here comes after that.
      {:ok, pid, _entry} = Lookup.lookup(client)
      %{4 => %{session: dc_session}} = :sys.get_state(pid).dc_sessions
      assert %{auth_keys: keys} = Agent.get(agent, & &1.data)
      assert Map.keys(keys) == [2, 4]
      ref = Process.monitor(dc_session)

      :ok = Telixir.log_out(client)
      assert_receive {:DOWN, ^ref, :process, ^dc_session, _reason}, 6_000
      assert :"auth.logOut" in FakeTelegram.calls(files.state)
      assert %{auth_keys: kept} = Agent.get(agent, & &1.data)
      assert Map.keys(kept) == [2]
      assert :sys.get_state(pid).dc_sessions == %{}

      # The next login gets a new session and key there, and imports itself again.
      {:ok, _user} = Telixir.login(client, phone: @phone, code: "22222")
      assert {:ok, ^data} = Telixir.download_media(client, doc)
      assert FakeTelegram.imports(files) == 2
    end

    test "a session not asked for in 5 minutes is closed; its key stays for next time" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      doc = document(77, 1_000, dc: 4)
      assert {:ok, ^data} = Telixir.download_media(client, doc)

      {:ok, pid, _entry} = Lookup.lookup(client)
      %{4 => %{session: dc_session}} = :sys.get_state(pid).dc_sessions
      ref = Process.monitor(dc_session)
      :sys.replace_state(pid, &put_in(&1.dc_sessions[4].used, &1.dc_sessions[4].used - 300_000))
      send(pid, :dc_idle)

      assert_receive {:DOWN, ^ref, :process, ^dc_session, _reason}, 2_000
      assert :sys.get_state(pid).dc_sessions == %{}
      assert Map.has_key?(:sys.get_state(pid).data.auth_keys, 4)

      # The saved key is taken as imported: no new import, the request just works.
      assert {:ok, ^data} = Telixir.download_media(client, doc)
      assert FakeTelegram.imports(files) == 1
    end

    test "when the home moves to a DC with a file session there, that session goes" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(files: %{{:document, 77} => data})
      assert {:ok, ^data} = Telixir.download_media(client, document(77, 1_000, dc: 4))

      {:ok, pid, _entry} = Lookup.lookup(client)
      %{4 => %{session: dc_session}} = :sys.get_state(pid).dc_sessions
      ref = Process.monitor(dc_session)

      assert {:ok, _entry} = Client.migrate(client, 4, 5_000)
      assert_receive {:DOWN, ^ref, :process, ^dc_session, _reason}, 2_000
      assert %{data: %{dc: 4}, dc_sessions: sessions} = :sys.get_state(pid)
      assert sessions == %{}
    end
  end

  test "a document on the home DC comes on its media session: no import, no updates there" do
    data = :crypto.strong_rand_bytes(5_000)
    %{client: client, home: home, files: files} = setup_dcs(home_files: %{{:document, 5} => data})

    assert {:ok, ^data} = Telixir.download_media(client, document(5, 5_000, dc: 2))
    assert FakeTelegram.imports(files) == 0
    assert :"upload.getFile" in FakeTelegram.calls(home.state)

    sent = sent_by_session()
    file_sessions = for {session, %{_: :"upload.getFile"}} <- sent, do: session
    [media] = Enum.uniq(file_sessions)
    quiet = %{_: :initConnection, query: %{_: :invokeWithoutUpdates}}
    assert {media, %{_: :invokeWithLayer, query: quiet}} in sent_shapes(sent)

    assert [_main | _others] =
             for({session, %{_: :invokeWithLayer}} <- sent, session != media, do: session)
  end

  test "a media session whose initConnection fails returns the error; the next download inits" do
    data = :crypto.strong_rand_bytes(5_000)
    %{client: client, home: home} = setup_dcs(home_files: %{{:document, 5} => data})
    earlier = FakeTelegram.calls(home.state)
    before = Enum.count(earlier, &(&1 == :"help.getNearestDc"))
    FakeTelegram.fail(home.state, :"help.getNearestDc", [{400, "CONNECTION_LAYER_INVALID"}])
    doc = document(5, 5_000, dc: 2)

    assert {:error, %Telixir.Error{code: 400}} = Telixir.download_media(client, doc)
    assert {:ok, ^data} = Telixir.download_media(client, doc)

    calls = FakeTelegram.calls(home.state)
    assert Enum.count(calls, &(&1 == :"help.getNearestDc")) == before + 2
  end

  # What the client sent so far, as {session id, request}, from the fake DCs' reports.
  defp sent_by_session(acc \\ []) do
    receive do
      {:fake_dc, %{session_id: session, body: body}} ->
        case Api.decode(body) do
          {:ok, request} -> sent_by_session([{session, request} | acc])
          {:error, _container} -> sent_by_session(acc)
        end
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Each request's wrappers, down to the first method that isn't one.
  defp sent_shapes(sent) do
    for {session, request} <- sent, do: {session, shape(request)}
  end

  defp shape(%{_: wrapper, query: query}) when wrapper in [:invokeWithLayer, :initConnection],
    do: %{_: wrapper, query: shape(query)}

  defp shape(%{_: name}), do: %{_: name}

  test "FILE_MIGRATE: the file is fetched from the DC named" do
    data = :crypto.strong_rand_bytes(5_000)

    %{client: client} =
      setup_dcs(files: %{{:document, 77} => data}, home_migrate: %{77 => 4})

    assert {:ok, ^data} = Telixir.download_media(client, document(77, 5_000, dc: 2))
  end

  describe "photos" do
    test "the largest size by default, another by type, an inline size without a request" do
      large = :crypto.strong_rand_bytes(@part + 10)
      small = :crypto.strong_rand_bytes(900)

      %{client: client, files: files} =
        setup_dcs(files: %{{:photo, 9, "y"} => large, {:photo, 9, "m"} => small})

      photo = photo(9, dc: 4, sizes: [{"m", 900}, {"y", byte_size(large)}], cached: {"s", "tiny"})

      assert Telixir.download_media(client, photo) == {:ok, large}
      assert Telixir.download_media(client, photo, size: "m") == {:ok, small}

      calls = length(FakeTelegram.calls(files.state))
      assert Telixir.download_media(client, photo, size: "s") == {:ok, "tiny"}
      assert length(FakeTelegram.calls(files.state)) == calls

      assert {:error, %Telixir.Error{type: :file_invalid, message: message}} =
               Telixir.download_media(client, photo, size: "z")

      assert message =~ ~s(no size "z")
    end
  end

  describe "file references" do
    test "a size without a byte count: one part after another until a short one" do
      for size <- [2 * @part, 2 * @part + 5, 10] do
        data = :crypto.strong_rand_bytes(size)
        %{client: client, files: files} = setup_dcs(files: %{{:photo, 9, "y"} => data})
        photo = photo(9, dc: 4, sizes: [{"y", nil}], cached: {"s", "tiny"})

        assert Telixir.download_media(client, photo) == {:ok, data}

        offsets =
          for {:"upload.getFile", %{offset: offset}} <- FakeTelegram.requests(files),
              do: offset

        expected = for n <- 0..div(size, @part), do: n * @part
        assert offsets == expected
      end
    end

    test "a size without a byte count whose second part fails, as a stream" do
      data = :crypto.strong_rand_bytes(2 * @part)
      %{client: client, files: files} = setup_dcs(files: %{{:photo, 9, "y"} => data})
      photo = photo(9, dc: 4, sizes: [{"y", nil}], cached: {"s", "tiny"})
      first = file_answer(binary_part(data, 0, @part))

      FakeTelegram.fail(files.state, :"upload.getFile", [
        {:answer, first},
        {400, "LOCATION_INVALID"}
      ])

      {:ok, stream} = Telixir.download_media(client, photo, to: :stream)
      assert_raise Telixir.Error, ~r/LOCATION_INVALID/, fn -> Enum.to_list(stream) end
    end

    test "an expired one is renewed through the message; without it, it's the error" do
      data = :crypto.strong_rand_bytes(2_000)
      fresh = document_tl(77, 2_000, dc: 4, file_reference: "fresh")

      stored =
        Defaults.object(:message,
          id: 10,
          peer_id: %{_: :peerUser, user_id: 7},
          media: %{_: :messageMediaDocument, document: fresh}
        )

      %{client: client} =
        setup_dcs(
          files: %{{:document, 77} => data},
          references: %{77 => "fresh"},
          stored_messages: %{10 => stored}
        )

      stale = document(77, 2_000, dc: 4, file_reference: "stale")
      message = %Telixir.Message{id: 10, chat_id: 7, client: client, media: stale}

      assert Telixir.download(message) == {:ok, data}
      assert Telixir.download!(message, to: :binary) == data

      assert {:error, %Telixir.Error{type: :file_reference_expired}} =
               Telixir.download_media(client, stale)
    end
  end

  test "a channel message's reference is renewed through channels.getMessages" do
    data = :crypto.strong_rand_bytes(2_000)
    fresh = document_tl(77, 2_000, dc: 4, file_reference: "fresh")

    stored =
      Defaults.object(:message,
        id: 11,
        peer_id: %{_: :peerChannel, channel_id: 5},
        media: %{_: :messageMediaDocument, document: fresh}
      )

    %{client: client, home: home} =
      setup_dcs(
        files: %{{:document, 77} => data},
        references: %{77 => "fresh"},
        stored_messages: %{11 => stored}
      )

    stale = document(77, 2_000, dc: 4, file_reference: "stale")

    chat = %Telixir.Chat{
      id: -1_000_000_000_005,
      type: :channel,
      access_hash: 50,
      title: "Listings"
    }

    message = %Telixir.Message{id: 11, chat_id: chat.id, chat: chat, client: client, media: stale}

    assert Telixir.download(message) == {:ok, data}
    assert :"channels.getMessages" in FakeTelegram.calls(home.state)
  end

  describe "errors" do
    test "a document that comes back shorter than its size, and the file isn't left", %{
      tmp_dir: dir
    } do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(files: %{{:document, 77} => data})
      path = Path.join(dir, "short.bin")

      assert {:error, %Telixir.Error{type: :protocol, message: message}} =
               Telixir.download_media(client, document(77, 2_000, dc: 4), to: path)

      assert message =~ "1000 bytes, not 2000"
      refute File.exists?(path)
      refute File.exists?(path <> ".part")

      assert_raise Telixir.Error, ~r/1000 bytes, not 2000/, fn ->
        {:ok, stream} = Telixir.download_media(client, document(77, 2_000, dc: 4), to: :stream)
        Enum.to_list(stream)
      end
    end

    test "a part after the first that fails: the download is the error, no file is left", %{
      tmp_dir: dir
    } do
      data = :crypto.strong_rand_bytes(3 * @part)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      path = Path.join(dir, "cut.bin")
      first = file_answer(binary_part(data, 0, @part))

      for to <- [path, :binary] do
        FakeTelegram.fail(files.state, :"upload.getFile", [
          {:answer, first},
          {400, "LOCATION_INVALID"}
        ])

        assert {:error, %Telixir.Error{type: :location_invalid}} =
                 Telixir.download_media(client, document(77, byte_size(data), dc: 4), to: to)
      end

      refute File.exists?(path)
      refute File.exists?(path <> ".part")
    end

    test "answers Telegram shouldn't give: a part over 512 KB, another type, a late redirect" do
      data = :crypto.strong_rand_bytes(2 * @part)
      %{client: client, files: files} = setup_dcs(files: %{{:document, 77} => data})
      doc = document(77, byte_size(data), dc: 4)
      first = file_answer(binary_part(data, 0, @part))

      redirect = %{
        _: :"upload.fileCdnRedirect",
        dc_id: 203,
        file_token: "t",
        encryption_key: <<0::256>>,
        encryption_iv: <<0::128>>,
        file_hashes: []
      }

      for {answers, message} <- [
            {[{:answer, file_answer(:binary.copy(<<0>>, @part + 1))}], "a part over 512 KB"},
            {[{:answer, %{_: :"upload.cdnFileReuploadNeeded", request_token: "r"}}],
             "upload.getFile answered upload.cdnFileReuploadNeeded"},
            {[{:answer, first}, {:answer, redirect}],
             "upload.getFile answered upload.fileCdnRedirect"}
          ] do
        FakeTelegram.fail(files.state, :"upload.getFile", answers)

        assert {:error, %Telixir.Error{type: :protocol, message: ^message}} =
                 Telixir.download_media(client, doc)
      end
    end

    test "nothing to download, a directory that doesn't exist, bad options", %{tmp_dir: dir} do
      %{client: client} = setup_dcs([])
      message = %Telixir.Message{id: 1, chat_id: 7, client: client, text: "no file"}

      assert {:error, %Telixir.Error{type: :file_invalid}} = Telixir.download(message)

      assert {:error, %Telixir.Error{type: :file_invalid}} =
               Telixir.download_media(client, %Telixir.Document{id: 1})

      missing = Path.join([dir, "nope", "file.bin"])

      assert {:error, %Telixir.Error{type: :file_invalid}} =
               Telixir.download_media(client, document(77, 10, dc: 4), to: missing)

      assert_raise ArgumentError, fn ->
        Telixir.download_media(client, document(77, 10, dc: 4), into: "x")
      end

      for {name, value} <- [
            parallel: 0,
            parallel: 17,
            progress: fn _one -> :ok end,
            max_size: 0,
            timeout: -1
          ] do
        assert_raise ArgumentError, ~r/#{name}: must be/, fn ->
          Telixir.download_media(client, document(77, 10, dc: 4), [{name, value}])
        end
      end

      assert_raise ArgumentError, ~r/to: must be/, fn ->
        Telixir.download_media(client, document(77, 10, dc: 4), to: :file)
      end
    end

    test "before login, no session is started on another DC" do
      %{client: client} = setup_dcs(login: false)

      assert {:error, %Telixir.Error{type: :unauthorized}} =
               Telixir.download_media(client, document(77, 10, dc: 4))

      {:ok, pid, _entry} = Lookup.lookup(client)
      assert :sys.get_state(pid).dc_sessions == %{}
    end

    test "to memory, up to :max_size: refused before any request when the size says so" do
      data = :crypto.strong_rand_bytes(2_000)

      %{client: client, files: files} =
        setup_dcs(files: %{{:document, 77} => data, {:photo, 9, "y"} => data})

      assert {:error, %Telixir.Error{type: :file_too_big}} =
               Telixir.download_media(client, document(77, 2_000, dc: 4), max_size: 1_000)

      refute :"upload.getFile" in FakeTelegram.calls(files.state)

      # A photo size without a known size: stopped while it comes.
      photo = photo(9, dc: 4, sizes: [{"y", nil}], cached: {"s", "tiny"})

      assert {:error, %Telixir.Error{type: :file_too_big}} =
               Telixir.download_media(client, photo, max_size: 1_000)
    end

    test "a progress callback that raises leaves no temporary file", %{tmp_dir: dir} do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(files: %{{:document, 77} => data})
      path = Path.join(dir, "file.bin")
      progress = fn _got, _total -> raise "the app's own bug" end

      assert_raise RuntimeError, "the app's own bug", fn ->
        Telixir.download_media(client, document(77, 1_000, dc: 4), to: path, progress: progress)
      end

      assert File.ls!(dir) == []
    end

    test "a message edited to carry another file isn't downloaded instead" do
      other = document_tl(99, 2_000, dc: 4, file_reference: "fresh")

      stored =
        Defaults.object(:message,
          id: 10,
          peer_id: %{_: :peerUser, user_id: 7},
          media: %{_: :messageMediaDocument, document: other}
        )

      %{client: client} =
        setup_dcs(
          files: %{{:document, 77} => "old"},
          references: %{77 => "fresh"},
          stored_messages: %{10 => stored}
        )

      stale = document(77, 3, dc: 4, file_reference: "stale")
      message = %Telixir.Message{id: 10, chat_id: 7, client: client, media: stale}

      assert {:error,
              %Telixir.Error{type: :file_invalid, message: "the message carries another file now"}} =
               Telixir.download(message)
    end

    test "a stream's timeout starts when it's first read" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(files: %{{:document, 77} => data})

      {:ok, stream} =
        Telixir.download_media(client, document(77, 1_000, dc: 4), to: :stream, timeout: 2_000)

      Process.sleep(2_100)
      parts = Enum.to_list(stream)
      assert IO.iodata_to_binary(parts) == data
    end
  end

  defp setup_dcs(opts) do
    files =
      FakeTelegram.start(
        dc: 4,
        accounts: @account,
        files: Keyword.get(opts, :files, %{}),
        references: Keyword.get(opts, :references, %{})
      )

    home =
      FakeTelegram.start(
        accounts: @account,
        other_dcs: [{4, files.port}],
        files: Keyword.get(opts, :home_files, %{}),
        migrate_files: Keyword.get(opts, :home_migrate, %{}),
        stored_messages: Keyword.get(opts, :stored_messages, %{}),
        directory: Keyword.get(opts, :directory, [])
      )

    name = {:download_test, make_ref()}

    client_opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, home.port},
      rsa_keys: [FakeServer.rsa().public],
      server_error_backoff: 0
    ]

    storage = if opts[:storage], do: [storage: opts[:storage]], else: []

    {:ok, _pid} = start_supervised({Telixir, storage ++ client_opts}, id: name)

    if Keyword.get(opts, :login, true),
      do: {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")

    %{client: name, home: home, files: files}
  end

  defp file_answer(bytes),
    do: %{_: :"upload.file", type: %{_: :"storage.filePartial"}, mtime: 0, bytes: bytes}

  defp document(id, size, opts) do
    raw = document_tl(id, size, opts)
    Telixir.Document.from_tl(%{_: :messageMediaDocument, document: raw})
  end

  defp document_tl(id, size, opts) do
    Defaults.object(:document,
      id: id,
      access_hash: id * 10,
      file_reference: Keyword.get(opts, :file_reference, "ref"),
      dc_id: Keyword.fetch!(opts, :dc),
      size: size,
      mime_type: "application/octet-stream"
    )
  end

  defp photo(id, opts) do
    {cached_type, cached_bytes} = Keyword.fetch!(opts, :cached)

    cached =
      Defaults.object(:photoCachedSize,
        type: cached_type,
        w: 10,
        h: 10,
        bytes: cached_bytes
      )

    listed = Keyword.fetch!(opts, :sizes)
    stored = Enum.with_index(listed, 1)

    sizes =
      [cached] ++
        for {{type, size}, index} <- stored do
          Defaults.object(:photoSize,
            type: type,
            w: index * 100,
            h: index * 100,
            size: size
          )
        end

    raw =
      Defaults.object(:photo,
        id: id,
        access_hash: id * 10,
        file_reference: "ref",
        dc_id: Keyword.fetch!(opts, :dc),
        sizes: sizes
      )

    Telixir.Photo.from_tl(%{_: :messageMediaPhoto, photo: raw})
  end

  # Windows has no Unix modes: the rest of the test still runs there.
  defp assert_owner_only(path) do
    case :os.type() do
      {:win32, _name} ->
        :ok

      _unix ->
        %File.Stat{mode: mode} = File.stat!(path)
        assert Bitwise.band(mode, 0o777) == 0o600
    end
  end
end
