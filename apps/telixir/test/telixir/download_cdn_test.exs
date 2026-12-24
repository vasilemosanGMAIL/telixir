defmodule Telixir.DownloadCdnTest do
  # Downloads Telegram redirects to a CDN DC, against three fake DCs over TCP: the home (DC 2),
  # the DC that stores the file (DC 4) and a CDN DC (DC 203), each with its own session.
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.Client.Download.Cdn
  alias Telixir.Client.Lookup
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @phone "+99966 2 1234"
  @account %{@phone => %{id: 42, password: nil}}
  @part 512 * 1024
  @key :binary.copy(<<7>>, 32)
  @iv :binary.copy(<<9>>, 16)

  describe "a document on a CDN" do
    test "comes from the CDN, decrypted and checked, with the hashes it lacks from the file DC" do
      data = :crypto.strong_rand_bytes(3 * @part + 100)
      %{client: client, home: home, files: files, cdn: cdn} = setup_dcs(data)

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}

      # Every part from the CDN; the file DC only redirected and gave hashes.
      assert cdn_offsets(cdn) == [0, @part, 2 * @part, 3 * @part]
      cdn_calls = FakeTelegram.calls(cdn.state)
      assert Enum.uniq(cdn_calls) == [:"upload.getCdnFile"]
      assert [%{cdn_supported: true, offset: 0}] = file_requests(files)
      assert :"upload.getCdnFileHashes" in FakeTelegram.calls(files.state)
      refute :"upload.reuploadCdnFile" in FakeTelegram.calls(files.state)
      assert FakeTelegram.imports(cdn) == 0

      # The CDN session stays: the next download asks for no keys again.
      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}
      assert calls(home, :"help.getCdnConfig") == 1
    end

    test "a file of one short part, and an empty one" do
      for data <- [:crypto.strong_rand_bytes(5_000), <<>>] do
        %{client: client, cdn: cdn} = setup_dcs(data)
        assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}
        assert cdn_offsets(cdn) == [0]
      end
    end

    test "a part the CDN doesn't have yet is reuploaded by the file DC, then fetched" do
      data = :crypto.strong_rand_bytes(@part + 10)
      %{client: client, files: files, cdn: cdn} = setup_dcs(data, cdn_reuploads: 1)

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}
      assert calls(files, :"upload.reuploadCdnFile") == 1
      assert cdn_offsets(cdn) == [0, 0, @part]
      assert [%{cdn_supported: true}] = file_requests(files)
    end

    test "a part the CDN still lacks after two reuploads comes from the file DC" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(data, cdn_reuploads: 3)
      :ok = TelemetryCapture.attach(client)

      assert Telixir.download_media(client, document(1_000)) == {:ok, data}
      assert calls(files, :"upload.reuploadCdnFile") == 2
      assert [%{cdn_supported: true}, %{cdn_supported: false, offset: 0}] = file_requests(files)
      assert_receive {:telemetry, [:telixir, :request, :retry], %{wait: 0}, meta}
      assert %{dc: 203, reason: :cdn_fallback, error: :protocol} = meta
    end

    test "a part that fails its hash check comes from the file DC, with a :cdn_fallback event" do
      data = :crypto.strong_rand_bytes(2 * @part + 1)
      %{client: client, files: files} = setup_dcs(data, cdn_tamper: [@part])
      :ok = TelemetryCapture.attach(client)

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}

      assert [%{cdn_supported: true}, %{cdn_supported: false, offset: @part}] =
               file_requests(files)

      assert_receive {:telemetry, [:telixir, :request, :retry], _wait, meta}
      assert %{dc: 203, method: :"upload.getCdnFile", reason: :cdn_fallback} = meta
    end

    test "FILE_TOKEN_INVALID from the CDN: the part comes from the file DC" do
      data = :crypto.strong_rand_bytes(@part + 1)
      %{client: client, files: files, cdn: cdn} = setup_dcs(data)
      :ok = FakeTelegram.fail(cdn.state, :"upload.getCdnFile", [{400, "FILE_TOKEN_INVALID"}])

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}
      assert [%{cdn_supported: true}, %{cdn_supported: false, offset: 0}] = file_requests(files)
    end

    test "FILE_TOKEN_INVALID for the hashes: the part comes from the file DC" do
      data = :crypto.strong_rand_bytes(@part + 1)
      %{client: client, files: files} = setup_dcs(data, listed: 0)

      :ok =
        FakeTelegram.fail(files.state, :"upload.getCdnFileHashes", [{400, "FILE_TOKEN_INVALID"}])

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}
      assert [%{cdn_supported: true}, %{offset: 0, cdn_supported: false}] = file_requests(files)
    end

    test "a part the file DC has no hash for comes from the file DC" do
      data = :crypto.strong_rand_bytes(@part + 1)
      %{client: client, files: files} = setup_dcs(data, listed: 0, hashes_served: false)

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}

      assert [%{cdn_supported: true}, %{offset: 0, cdn_supported: false}, %{offset: @part}] =
               file_requests(files)
    end

    test "a hash of no bytes checks nothing: the part comes from the file DC" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(data, listed: 0)
      empty = %{_: :fileHash, offset: 0, limit: 0, hash: :crypto.hash(:sha256, <<>>)}
      :ok = FakeTelegram.fail(files.state, :"upload.getCdnFileHashes", [{:answer, [empty]}])

      assert Telixir.download_media(client, document(1_000)) == {:ok, data}
      assert [%{cdn_supported: true}, %{offset: 0, cdn_supported: false}] = file_requests(files)
    end

    test "a hash range that runs past the part fails it: the part comes from the file DC" do
      # 100 KB ranges: the sixth starts inside the first part and ends in the second, and
      # none starts where the second part does.
      data = :crypto.strong_rand_bytes(@part + 1)
      %{client: client, files: files} = setup_dcs(data, hash_size: 100 * 1024, listed: 10)

      assert Telixir.download_media(client, document(byte_size(data))) == {:ok, data}

      assert [%{cdn_supported: true}, %{offset: 0, cdn_supported: false}, %{offset: @part}] =
               file_requests(files)
    end

    test "with no size known, a CDN can't cut the file short: the file DC sends the last part" do
      hashed = 128 * 1024
      data = :crypto.strong_rand_bytes(@part + 2 * hashed)
      unsized = %{document(byte_size(data)) | size: nil}

      # The first range alone, its hash right: of the first part, then of the second.
      first_cut = [cdn_answer(data, 0, hashed)]
      second_cut = [cdn_answer(data, 0, @part), cdn_answer(data, @part, hashed)]

      for answers <- [first_cut, second_cut] do
        %{client: client, files: files, cdn: cdn} = setup_dcs(data)
        :ok = FakeTelegram.fail(cdn.state, :"upload.getCdnFile", answers)

        assert Telixir.download_media(client, unsized) == {:ok, data}
        requests = file_requests(files)
        assert List.last(requests).cdn_supported == false
      end
    end

    test "a reupload the file DC refuses: FILE_TOKEN_INVALID falls back, others are the error" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, files: files} = setup_dcs(data, cdn_reuploads: 1)

      :ok =
        FakeTelegram.fail(files.state, :"upload.reuploadCdnFile", [{400, "FILE_TOKEN_INVALID"}])

      assert Telixir.download_media(client, document(1_000)) == {:ok, data}
      assert [%{cdn_supported: true}, %{cdn_supported: false, offset: 0}] = file_requests(files)

      refused = setup_dcs(data, cdn_reuploads: 1)

      :ok =
        FakeTelegram.fail(refused.files.state, :"upload.reuploadCdnFile", [
          {400, "FILE_PART_INVALID"}
        ])

      assert {:error, %Telixir.Error{message: "FILE_PART_INVALID"}} =
               Telixir.download_media(refused.client, document(1_000))
    end

    test "answers Telegram shouldn't give: a CDN part too long, another type, odd hashes" do
      data = :crypto.strong_rand_bytes(1_000)
      other = %{_: :"upload.file", type: %{_: :"storage.filePartial"}, mtime: 0, bytes: "x"}

      for {where, method, answer, message} <- [
            {:cdn, :"upload.getCdnFile",
             %{_: :"upload.cdnFile", bytes: :binary.copy(<<0>>, @part + 16)},
             "a CDN part longer than asked for"},
            {:cdn, :"upload.getCdnFile", other, "upload.getCdnFile answered upload.file"},
            # A vector is decoded by its type: anything else doesn't decode.
            {:files, :"upload.getCdnFileHashes", other, "MTProto error: {:decode, :malformed}"}
          ] do
        fakes = setup_dcs(data, listed: 0)
        :ok = FakeTelegram.fail(fakes[where].state, method, [{:answer, answer}])

        assert {:error, %Telixir.Error{type: :protocol, message: ^message}} =
                 Telixir.download_media(fakes.client, document(1_000))
      end
    end

    test "AUTH_KEY_UNREGISTERED from the CDN is the error: no login is exported for it" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, home: home, cdn: cdn} = setup_dcs(data)
      :ok = FakeTelegram.fail(cdn.state, :"upload.getCdnFile", [{401, "AUTH_KEY_UNREGISTERED"}])

      assert {:error, %Telixir.Error{code: 401}} = Telixir.download_media(client, document(1_000))
      # The file DC's login only (DC 4), none for the CDN (DC 203).
      exports =
        for {:"auth.exportAuthorization", %{dc_id: dc}} <- FakeTelegram.requests(home), do: dc

      assert exports == [4]
      assert FakeTelegram.imports(cdn) == 0
    end

    test "other CDN errors are the download's error" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, cdn: cdn} = setup_dcs(data)
      :ok = FakeTelegram.fail(cdn.state, :"upload.getCdnFile", [{400, "LIMIT_INVALID"}])

      assert {:error, %Telixir.Error{type: :limit_invalid}} =
               Telixir.download_media(client, document(1_000))
    end

    test "the CDN DC's key isn't saved" do
      data = :crypto.strong_rand_bytes(1_000)
      agent = start_supervised!(%{id: :storage, start: {Telixir.Storage.Memory, :start_link, []}})
      %{client: client} = setup_dcs(data, storage: {Telixir.Storage.Memory, agent: agent})

      assert Telixir.download_media(client, document(1_000)) == {:ok, data}
      assert %{auth_keys: keys} = Agent.get(agent, & &1.data)
      assert Map.keys(keys) == [2, 4]
    end

    test "a logout stops the CDN session without sending it auth.logOut" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client, cdn: cdn} = setup_dcs(data)
      assert Telixir.download_media(client, document(1_000)) == {:ok, data}
      {:ok, pid, _entry} = Lookup.lookup(client)
      %{203 => %{session: session, cdn?: true}} = :sys.get_state(pid).dc_sessions
      ref = Process.monitor(session)

      :ok = Telixir.log_out(client)
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}, 6_000
      refute :"auth.logOut" in FakeTelegram.calls(cdn.state)
    end
  end

  describe "a CDN that can't be used" do
    test "a redirect with a key or IV of the wrong size" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(data, key: :binary.copy(<<7>>, 16))

      assert {:error,
              %Telixir.Error{type: :protocol, message: "a CDN redirect with a bad key or IV"}} =
               Telixir.download_media(client, document(1_000))
    end

    test "help.getCdnConfig without a usable key for the DC" do
      data = :crypto.strong_rand_bytes(1_000)

      for keys <- [%{}, %{203 => "not a key"}, %{204 => FakeTelegram.Files.fake_server_pem()}] do
        %{client: client} = setup_dcs(data, cdn_keys: keys)

        assert {:error, %Telixir.Error{type: :protocol, message: message}} =
                 Telixir.download_media(client, document(1_000))

        assert message == "help.getCdnConfig has no key for DC 203"
      end
    end

    test "only the keys help.getCdnConfig lists are trusted: with another one, no answer" do
      data = :crypto.strong_rand_bytes(1_000)
      other = :public_key.generate_key({:rsa, 2048, 65_537})
      public = {:RSAPublicKey, elem(other, 2), elem(other, 3)}
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPublicKey, public)])
      %{client: client, cdn: cdn} = setup_dcs(data, cdn_keys: %{203 => pem})

      assert {:error, %Telixir.Error{type: :timeout}} =
               Telixir.download_media(client, document(1_000), timeout: 1_500)

      assert FakeTelegram.calls(cdn.state) == []
    end

    test "a CDN DC that the config doesn't list" do
      data = :crypto.strong_rand_bytes(1_000)
      keys = %{203 => FakeTelegram.Files.fake_server_pem()}
      %{client: client} = setup_dcs(data, list_cdn: false, cdn_keys: keys)

      assert {:error, %Telixir.Error{message: "no address for CDN DC 203"}} =
               Telixir.download_media(client, document(1_000))
    end

    test "a redirect to a DC that has a file session isn't taken for a CDN" do
      data = :crypto.strong_rand_bytes(1_000)
      %{client: client} = setup_dcs(data, cdn_dc: 4)

      assert {:error, %Telixir.Error{message: "DC 4 isn't a CDN DC"}} =
               Telixir.download_media(client, document(1_000))
    end
  end

  describe "decrypt/3" do
    test "is AES-256-CTR with the IV's last 4 bytes set to offset / 16, big-endian" do
      key = :crypto.strong_rand_bytes(32)
      iv = :crypto.strong_rand_bytes(16)
      plain = :crypto.strong_rand_bytes(3 * 16 + 5)
      offset = 3 * @part

      # The keystream block by block, from the spec: AES of the IV with its counter.
      <<prefix::binary-12, _counter::binary-4>> = iv

      stream =
        for block <- 0..3, into: <<>> do
          counter = <<prefix::binary, div(offset, 16) + block::big-32>>
          :crypto.crypto_one_time(:aes_256_ecb, key, counter, true)
        end

      expected = :crypto.exor(plain, binary_part(stream, 0, byte_size(plain)))
      assert Cdn.decrypt(%{key: key, iv: iv}, offset, plain) == expected
      assert Cdn.decrypt(%{key: key, iv: iv}, offset, expected) == plain
    end
  end

  defp setup_dcs(data, opts \\ []) do
    %{home: home} = fakes = start_fakes(data, opts)
    name = start_client(home, opts)

    if opts[:cdn_dc] == 4 do
      # A file session on DC 4 first, so the redirect names a DC that isn't a CDN.
      {:ok, _target} = Client.dc_session(name, 4, 5_000)
    end

    Map.put(fakes, :client, name)
  end

  defp start_fakes(data, opts) do
    cdn_dc = Keyword.get(opts, :cdn_dc, 203)

    file = %{
      dc: cdn_dc,
      token: "token-77",
      key: Keyword.get(opts, :key, @key),
      iv: @iv,
      bytes: data,
      listed: Keyword.get(opts, :listed, 2),
      hash_size: Keyword.get(opts, :hash_size, 128 * 1024),
      hashes_served: Keyword.get(opts, :hashes_served, true)
    }

    cdn_files = %{77 => file}

    cdn =
      FakeTelegram.start(
        dc: 203,
        cdn_files: cdn_files,
        cdn_reuploads: Keyword.get(opts, :cdn_reuploads, 0),
        cdn_tamper: Keyword.get(opts, :cdn_tamper, [])
      )

    files = FakeTelegram.start(dc: 4, accounts: @account, cdn_files: cdn_files)
    cdn_dcs = if Keyword.get(opts, :list_cdn, true), do: [{203, cdn.port}], else: []

    home =
      FakeTelegram.start(
        accounts: @account,
        other_dcs: [{4, files.port}],
        cdn_dcs: cdn_dcs,
        cdn_keys: opts[:cdn_keys]
      )

    %{home: home, files: files, cdn: cdn}
  end

  defp start_client(home, opts) do
    name = {:download_cdn_test, make_ref()}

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
    {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    name
  end

  defp cdn_answer(data, offset, size) do
    bytes = Cdn.decrypt(%{key: @key, iv: @iv}, offset, binary_part(data, offset, size))
    {:answer, %{_: :"upload.cdnFile", bytes: bytes}}
  end

  defp calls(fake, method) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == method))
  end

  defp document(size) do
    raw =
      Defaults.object(:document,
        id: 77,
        access_hash: 770,
        file_reference: "ref",
        dc_id: 4,
        size: size,
        mime_type: "application/octet-stream"
      )

    Telixir.Document.from_tl(%{_: :messageMediaDocument, document: raw})
  end

  # Parts are fetched up to 4 at once (Telixir.Client.Download.Parts), so they reach the fakes in
  # any
  # order: the offsets are sorted.
  defp cdn_offsets(cdn) do
    offsets =
      for {:"upload.getCdnFile", request} <- FakeTelegram.requests(cdn), do: request.offset

    Enum.sort(offsets)
  end

  # The first request (the one the file DC redirects to the CDN) comes alone; the parts that
  # fall back to the file DC after it come in any order, so they're sorted by offset.
  defp file_requests(files) do
    requests = for {:"upload.getFile", request} <- FakeTelegram.requests(files), do: request

    case requests do
      [first | parts] -> [first | Enum.sort_by(parts, & &1.offset)]
      [] -> []
    end
  end
end
