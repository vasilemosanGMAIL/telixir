defmodule Telixir.Client.Download.Cdn do
  @moduledoc """
  The parts of a download that Telegram redirected to a CDN DC (`upload.fileCdnRedirect`),
  for `Telixir.Client.Download.Parts`.

  A CDN DC holds popular files encrypted, and is trusted with nothing else: it knows no
  account (`Telixir.Client.DcSession.open_cdn/3`), and every part it sends is checked.

    * **Decrypted** with AES-256-CTR: the redirect's key, and its IV with the last 4 bytes
      replaced by the part's offset / 16 (big-endian).
    * **Checked** against the SHA-256 hashes of the file's ranges (`fileHash`, 128 KB each in
      practice), which come from the file's own DC: with the redirect, and with
      `upload.getCdnFileHashes` for ranges the part needs and the redirect didn't list. Every
      range of a part is checked, and a hash that doesn't cover the part's bytes fails it.
    * **Reuploaded** when the CDN doesn't have the part yet (`upload.cdnFileReuploadNeeded`):
      `upload.reuploadCdnFile` on the file's DC, then the CDN again, at most twice.

  A part the CDN can't give (`FILE_TOKEN_INVALID`, `REQUEST_TOKEN_INVALID`, a part still not
  uploaded after two reuploads), that the file's DC has no hash for, or that fails its hash
  check comes from the file's DC
  instead: `fetch/3` answers `{:fallback, error}`, and the download goes on. Hashes fetched
  for one part aren't shared with the others: each part asks for those it lacks.
  """

  alias Telixir.Client.DcSession
  alias Telixir.Client.Requests

  @reuploads 2
  @fallbacks [:file_token_invalid, :request_token_invalid]

  @typedoc """
  A download on a CDN: the CDN DC's session, the redirect's token, key and IV, and the hashes
  known so far (offset => `{limit, sha256}`).
  """
  @type t :: %{
          handle: DcSession.handle(),
          token: binary(),
          key: <<_::256>>,
          iv: <<_::128>>,
          hashes: %{non_neg_integer() => {pos_integer(), binary()}}
        }

  @typedoc "An `upload.fileCdnRedirect`, as `open/3` takes it (`redirect/1`)."
  @type redirect :: %{
          dc_id: pos_integer(),
          token: binary(),
          key: binary(),
          iv: binary(),
          hashes: [map()]
        }

  @typedoc "What `fetch/3` needs of the download: the file DC's session, the deadline, this."
  @type job :: %{
          required(:handle) => DcSession.handle(),
          required(:deadline) => integer() | :infinity,
          required(:cdn) => t(),
          optional(atom()) => term()
        }

  @doc "Opens the CDN DC `redirect` names, for the download of `client` (before `deadline`)."
  @spec open(term(), redirect(), integer() | :infinity) ::
          {:ok, t()} | {:error, Telixir.Error.t()}
  def open(client, %{key: key, iv: iv} = redirect, deadline)
      when byte_size(key) == 32 and byte_size(iv) == 16 do
    with {:ok, handle} <- DcSession.open_cdn(client, redirect.dc_id, deadline) do
      cdn = %{handle: handle, token: redirect.token, key: key, iv: iv, hashes: %{}}
      {:ok, with_hashes(cdn, redirect.hashes)}
    end
  end

  def open(_client, _redirect, _deadline),
    do: {:error, Telixir.Error.new(:protocol, "a CDN redirect with a bad key or IV")}

  @doc """
  The redirect in an `upload.fileCdnRedirect`, as `open/3` takes it (the key and IV are
  checked there).
  """
  @spec redirect(%{:_ => :"upload.fileCdnRedirect", optional(atom()) => term()}) :: redirect()
  def redirect(%{_: :"upload.fileCdnRedirect"} = answer) do
    %{
      dc_id: answer.dc_id,
      token: answer.file_token,
      key: answer.encryption_key,
      iv: answer.encryption_iv,
      hashes: answer.file_hashes
    }
  end

  @doc """
  The `limit` bytes at `offset`, from the CDN, decrypted and checked; or `{:fallback, error}`
  when they should come from the file's DC instead (see the module doc).
  """
  @spec fetch(job(), non_neg_integer(), pos_integer()) ::
          {:ok, binary()} | {:fallback, Telixir.Error.t()} | {:error, Telixir.Error.t()}
  def fetch(job, offset, limit), do: fetch(job, offset, limit, @reuploads)

  defp fetch(job, offset, limit, reuploads) do
    request = %{_: :"upload.getCdnFile", file_token: job.cdn.token, offset: offset, limit: limit}

    case DcSession.invoke_on(job.cdn.handle, request, part_deadline(job)) do
      {:ok, %{_: :"upload.cdnFile", bytes: bytes}} when byte_size(bytes) <= limit ->
        checked(job, offset, decrypt(job.cdn, offset, bytes))

      {:ok, %{_: :"upload.cdnFile"}} ->
        {:error, Telixir.Error.new(:protocol, "a CDN part longer than asked for")}

      {:ok, %{_: :"upload.cdnFileReuploadNeeded"}} when reuploads == 0 ->
        {:fallback, Telixir.Error.new(:protocol, "the CDN still lacks the part after reuploads")}

      {:ok, %{_: :"upload.cdnFileReuploadNeeded", request_token: token}} ->
        reupload(job, {offset, limit, reuploads}, token)

      {:ok, %{_: name}} ->
        {:error, Telixir.Error.new(:protocol, "upload.getCdnFile answered #{name}")}

      {:error, error} ->
        fallback_or_error(error)
    end
  end

  # The file's DC uploads the part to the CDN and answers with hashes, which the part keeps.
  defp reupload(job, {offset, limit, reuploads}, request_token) do
    request = %{
      _: :"upload.reuploadCdnFile",
      file_token: job.cdn.token,
      request_token: request_token
    }

    case DcSession.invoke_on(job.handle, request, part_deadline(job)) do
      {:ok, hashes} when is_list(hashes) ->
        hashed = %{job | cdn: with_hashes(job.cdn, hashes)}
        fetch(hashed, offset, limit, reuploads - 1)

      {:error, error} ->
        fallback_or_error(error)
    end
  end

  defp fallback_or_error(%Telixir.Error{type: type} = error) when type in @fallbacks,
    do: {:fallback, error}

  defp fallback_or_error(error), do: {:error, error}

  @doc """
  Decrypts `bytes` found at `offset` (a multiple of 16) of the file with the CDN's key and IV.
  It's AES-256-CTR, so the same call encrypts.
  """
  @spec decrypt(%{key: <<_::256>>, iv: <<_::128>>}, non_neg_integer(), binary()) :: binary()
  # AES-256-CTR is what Telegram's CDN uses, not our choice. It's unauthenticated: the bytes
  # are checked against the SHA-256 hashes from the file's own DC before they're used.
  # sobelow_skip ["Crypto.WeakCipher"]
  def decrypt(%{key: key, iv: <<prefix::binary-12, _counter::binary-4>>}, offset, bytes) do
    iv = <<prefix::binary, div(offset, 16)::big-32>>
    :crypto.crypto_one_time(:aes_256_ctr, key, iv, bytes, true)
  end

  # Every hash range from offset to the part's end must be known and match.
  defp checked(job, offset, bytes), do: checked(job, offset, offset, bytes)

  defp checked(_job, _start, _at, <<>> = _rest), do: {:ok, <<>>}

  defp checked(job, start, at, bytes) do
    case hash_at(job, at) do
      {:ok, job, {limit, hash}} -> compare(job, {start, at, limit, hash}, bytes)
      {:fallback, error} -> {:fallback, error}
      {:error, error} -> fallback_or_error(error)
    end
  end

  # The last range of a file may be shorter than its limit, but only at the part's end.
  defp compare(job, {start, at, limit, hash}, bytes) do
    skip = at - start
    rest = byte_size(bytes) - skip
    length = min(limit, rest)
    range = binary_part(bytes, skip, length)

    cond do
      :crypto.hash(:sha256, range) != hash ->
        {:fallback, Telixir.Error.new(:protocol, "a CDN part failed its hash check")}

      length == rest ->
        {:ok, bytes}

      true ->
        checked(job, start, at + limit, bytes)
    end
  end

  defp hash_at(%{cdn: %{hashes: hashes}} = job, at) when is_map_key(hashes, at),
    do: {:ok, job, Map.fetch!(hashes, at)}

  defp hash_at(job, at) do
    request = %{_: :"upload.getCdnFileHashes", file_token: job.cdn.token, offset: at}

    case DcSession.invoke_on(job.handle, request, part_deadline(job)) do
      # A vector, always: the session decodes the answer by the method's type.
      {:ok, listed} ->
        hashed = %{job | cdn: with_hashes(job.cdn, listed)}
        listed_at(hashed, at)

      {:error, error} ->
        {:error, error}
    end
  end

  defp listed_at(job, at) do
    case job.cdn.hashes do
      %{^at => found} -> {:ok, job, found}
      _missing -> {:fallback, Telixir.Error.new(:protocol, "no CDN hash for offset #{at}")}
    end
  end

  # Only ranges that can cover bytes: a hash of limit 0 would check nothing.
  defp with_hashes(cdn, listed) do
    known =
      for %{offset: offset, limit: limit, hash: hash} <- listed,
          is_integer(offset) and offset >= 0 and is_integer(limit) and limit > 0,
          into: cdn.hashes,
          do: {offset, {limit, hash}}

    %{cdn | hashes: known}
  end

  defp part_deadline(job) do
    timeout = min(Requests.left(job.deadline), 60_000)
    Requests.deadline(timeout)
  end
end
