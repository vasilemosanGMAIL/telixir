defmodule FakeTelegram.Files do
  @moduledoc """
  The file side of `FakeTelegram`: logins carried to another DC (`auth.exportAuthorization`,
  `auth.importAuthorization`) and `upload.getFile`. Messages fetched again for a renewed file
  reference come from `FakeTelegram.History`.

  Options of `FakeTelegram.start/1` it reads:

    * `:files` - what this DC stores: `{:document, id}` or `{:photo, id, size_type}` => bytes
    * `:references` - id => the file reference that works now; others get
      `FILE_REFERENCE_EXPIRED` (any reference works for an id not listed)
    * `:migrate_files` - id => the DC to answer `FILE_MIGRATE_X` with

  Like Telegram, a DC answers files only to an account signed in there (by code, or by an
  imported login: `AUTH_KEY_UNREGISTERED` otherwise), and checks the offset and limit:
  multiples of 4 KB, a limit that divides 1 MB, and no part across a 1 MB boundary.

  CDN: `:cdn_files` maps a document id to `%{dc:, token:, key:, iv:, bytes:}` (optionally
  `listed:`, how many hashes the redirect carries, default 2; `hash_size:`, the size of the
  hashed ranges, default 128 KB; `hashes_served: false` to answer `upload.getCdnFileHashes`
  with none). The same map serves both sides:

    * the file DC answers `upload.getFile` with `cdn_supported` for such a document with
      `upload.fileCdnRedirect` (and without it, with the bytes), `upload.getCdnFileHashes`
      with the 8 hashes (128 KB ranges) from the offset, `upload.reuploadCdnFile` with every
      hash, and `help.getCdnConfig` with `:cdn_keys` (dc => PEM; by default the fake
      server's key for each of `:cdn_dcs`)
    * a CDN DC (any fake given the map) answers `upload.getCdnFile` by token with the part
      encrypted, needing no login; the first `:cdn_reuploads` calls get
      `upload.cdnFileReuploadNeeded` instead, and parts at the offsets in `:cdn_tamper` come
      with a byte changed
  """

  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  @mb 1024 * 1024
  @hash_size 128 * 1024

  @doc "Answers a file request, given the fake's state agent."
  @spec handle(pid(), map()) :: term()
  def handle(state, %{_: :"auth.exportAuthorization", dc_id: dc}) do
    case Agent.get(state, &{&1.signed_in, &1.dc}) do
      {nil, _dc} -> {:error, 401, "AUTH_KEY_UNREGISTERED"}
      {_phone, ^dc} -> {:error, 400, "DC_ID_INVALID"}
      {phone, _dc} -> %{_: :"auth.exportedAuthorization", id: 1, bytes: "export:" <> phone}
    end
  end

  def handle(state, %{_: :"auth.importAuthorization", bytes: "export:" <> phone}) do
    case Agent.get(state, &Map.get(&1.accounts, phone)) do
      nil ->
        {:error, 400, "AUTH_BYTES_INVALID"}

      account ->
        Agent.update(state, &%{&1 | signed_in: phone, imports: &1.imports + 1})
        user = Defaults.object(:user, id: account.id, first_name: "Test", self: true)
        Defaults.object(:"auth.authorization", user: user)
    end
  end

  def handle(_state, %{_: :"auth.importAuthorization"}), do: {:error, 400, "AUTH_BYTES_INVALID"}

  def handle(state, %{_: :"upload.getFile", location: %{id: id}} = request) do
    fake = Agent.get(state, & &1)

    case fake.cdn_files do
      %{^id => file} when fake.signed_in != nil -> cdn_get_file(file, request)
      _other -> get_file(fake, request)
    end
  end

  def handle(state, %{_: :"help.getCdnConfig"}) do
    fake = Agent.get(state, & &1)
    pem = fake_server_pem()
    keys = fake.cdn_keys || Map.new(fake.cdn_dcs, fn {dc, _port} -> {dc, pem} end)
    listed = for {dc, key} <- keys, do: %{_: :cdnPublicKey, dc_id: dc, public_key: key}
    %{_: :cdnConfig, public_keys: listed}
  end

  def handle(state, %{_: :"upload.getCdnFileHashes", file_token: token, offset: offset}) do
    case cdn_file(state, token) do
      nil ->
        {:error, 400, "FILE_TOKEN_INVALID"}

      %{hashes_served: false} ->
        []

      file ->
        file
        |> hashes()
        |> Enum.drop_while(&(&1.offset < offset))
        |> Enum.take(8)
    end
  end

  def handle(state, %{_: :"upload.reuploadCdnFile", file_token: token}) do
    case cdn_file(state, token) do
      nil -> {:error, 400, "FILE_TOKEN_INVALID"}
      file -> hashes(file)
    end
  end

  def handle(state, %{_: :"upload.getCdnFile", file_token: token, offset: offset, limit: limit}) do
    case {cdn_file(state, token), reupload?(state)} do
      {nil, _reupload} -> {:error, 400, "FILE_TOKEN_INVALID"}
      {_file, true} -> %{_: :"upload.cdnFileReuploadNeeded", request_token: "request"}
      {file, false} -> cdn_part(state, file, offset, limit)
    end
  end

  defp get_file(fake, %{location: %{id: id} = location, offset: offset, limit: limit}) do
    cond do
      fake.signed_in == nil ->
        {:error, 401, "AUTH_KEY_UNREGISTERED"}

      Map.has_key?(fake.migrate_files, id) ->
        {:error, 303, "FILE_MIGRATE_#{fake.migrate_files[id]}"}

      expired?(fake.references, location) ->
        {:error, 400, "FILE_REFERENCE_EXPIRED"}

      not valid_range?(offset, limit) ->
        {:error, 400, "LIMIT_INVALID"}

      true ->
        file_part(fake.files, location, offset, limit)
    end
  end

  # With cdn_supported, the redirect; without, the bytes, as the file's own DC gives them.
  defp cdn_get_file(file, %{cdn_supported: true}), do: redirect(file)

  defp cdn_get_file(file, %{offset: offset, limit: limit}) do
    part = binary_slice(file.bytes, offset, limit)
    %{_: :"upload.file", type: %{_: :"storage.filePartial"}, mtime: 0, bytes: part}
  end

  defp redirect(file) do
    all = hashes(file)

    %{
      _: :"upload.fileCdnRedirect",
      dc_id: file.dc,
      file_token: file.token,
      encryption_key: file.key,
      encryption_iv: file.iv,
      file_hashes: Enum.take(all, Map.get(file, :listed, 2))
    }
  end

  defp cdn_file(state, token) do
    files = Agent.get(state, & &1.cdn_files)
    Enum.find_value(files, fn {_id, file} -> if file.token == token, do: file end)
  end

  defp reupload?(state) do
    Agent.get_and_update(state, fn
      %{cdn_reuploads: 0} = fake -> {false, fake}
      fake -> {true, %{fake | cdn_reuploads: fake.cdn_reuploads - 1}}
    end)
  end

  defp cdn_part(state, file, offset, limit) do
    plain = binary_slice(file.bytes, offset, limit)
    # Written from the spec, apart from the client's Telixir.Client.Download.Cdn.decrypt/3.
    <<prefix::binary-12, _counter::binary-4>> = file.iv
    iv = <<prefix::binary, div(offset, 16)::big-32>>
    encrypted = :crypto.crypto_one_time(:aes_256_ctr, file.key, iv, plain, true)
    tampered? = offset in Agent.get(state, & &1.cdn_tamper)
    %{_: :"upload.cdnFile", bytes: if(tampered?, do: flip(encrypted), else: encrypted)}
  end

  defp flip(<<first, rest::binary>>), do: <<Bitwise.bxor(first, 1), rest::binary>>
  defp flip(<<>>), do: <<>>

  @doc "The SHA-256 hashes of a CDN file's 128 KB ranges, as `fileHash` objects."
  @spec hashes(%{bytes: binary()}) :: [map()]
  def hashes(%{bytes: bytes} = file) do
    size = Map.get(file, :hash_size, @hash_size)

    for offset <- 0..(byte_size(bytes) - 1)//size, byte_size(bytes) > 0 do
      range = binary_slice(bytes, offset, size)
      %{_: :fileHash, offset: offset, limit: byte_size(range), hash: :crypto.hash(:sha256, range)}
    end
  end

  @doc "The fake server's public key in PEM, as `help.getCdnConfig` sends keys."
  @spec fake_server_pem() :: String.t()
  def fake_server_pem do
    %{n: n, e: e} = FakeServer.rsa().public
    :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPublicKey, {:RSAPublicKey, n, e})])
  end

  defp expired?(references, %{id: id, file_reference: reference}) do
    case Map.fetch(references, id) do
      {:ok, current} -> reference != current
      :error -> false
    end
  end

  defp valid_range?(offset, limit) do
    rem(offset, 4096) == 0 and rem(limit, 4096) == 0 and limit > 0 and rem(@mb, limit) == 0 and
      div(offset, @mb) == div(offset + limit - 1, @mb)
  end

  defp file_part(files, location, offset, limit) do
    case Map.fetch(files, key(location)) do
      {:ok, bytes} ->
        part = binary_slice(bytes, offset, limit)
        %{_: :"upload.file", type: %{_: :"storage.filePartial"}, mtime: 0, bytes: part}

      :error ->
        {:error, 400, "LOCATION_INVALID"}
    end
  end

  defp key(%{_: :inputDocumentFileLocation, id: id}), do: {:document, id}
  defp key(%{_: :inputPhotoFileLocation, id: id, thumb_size: type}), do: {:photo, id, type}
end
