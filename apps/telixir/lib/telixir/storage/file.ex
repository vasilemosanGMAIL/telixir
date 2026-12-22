defmodule Telixir.Storage.File do
  @moduledoc """
  A `Telixir.Storage` that keeps one encrypted file per account.

      {Telixir.Storage.File, path: "/var/lib/myapp/agent42.session", key: session_key}

  Options:

    * `:path` - the file (required); its directory must exist
    * `:key` - 32 random bytes (required), for example
      `Base.decode64!(System.fetch_env!("TG_SESSION_KEY"))`. Generate one with
      `:crypto.strong_rand_bytes(32) |> Base.encode64()` and keep it out of the repository.

  The file is AES-256-GCM encrypted and authenticated: a changed byte or a wrong key makes
  `load/1` return `{:error, :decrypt_failed}`, never garbage; a file that decrypts but holds
  data this version can't read returns `{:error, :invalid_data}`. Reading never raises, so the
  session's contents can't end up in a stack trace. Writes go to a new temporary file with a
  random name next to it (`path.<random>.tmp`, created exclusively, so a file or link someone
  planted there is never followed), readable by its owner only, flushed to disk and then
  renamed over the old one, so a crash or a power loss can't leave half a file, or an empty
  one. A failed write removes its temporary file.

  Mode `0600` is set right after the file is created, before any byte goes in (Erlang can't
  create a file with a mode): for that moment it has the umask's mode, so keep the folder
  readable by its owner only. The bytes are encrypted either way. Windows has no such mode,
  and some Linux volumes (vfat, CIFS, some container volumes) can't set it: there the folder's
  access rules apply.

  The encryption is bound to the file's name: a session file copied over another account's
  (same key, other name) fails to load with `{:error, :decrypt_failed}` instead of logging
  that account in as the other one. Moving a file to another folder is fine; renaming it
  makes it unreadable. Files written before this binding (format v1) still load, and the
  next save rewrites them in the new format.

  Peers go to a second file next to it, `path <> ".peers"`, encrypted the same way with the
  same key. They change at their own pace (every 30 s at most), so the session file, saved
  every few seconds, doesn't grow with them. `put_peers/2` reads, merges and rewrites it.
  """

  @behaviour Telixir.Storage

  alias Telixir.Client.Sealed

  # The client keeps this in its state: inspect/1 (and so crash reports) never show the key.
  @derive {Inspect, except: [:key]}
  @enforce_keys [:path, :key]
  defstruct [:path, :key]

  @typedoc "The storage state: the file and its key."
  @type t :: %__MODULE__{path: Path.t(), key: <<_::256>>}

  # v2 binds the ciphertext to the file's name; v1 (one constant per kind) is only read.
  @aad "tg-storage-v2:"
  @peers_aad "tg-peers-v2:"
  @v1_aad "tg-storage-v1"
  @v1_peers_aad "tg-peers-v1"

  @impl Telixir.Storage
  def init(opts) do
    with {:ok, path} <- Keyword.fetch(opts, :path),
         {:ok, <<_bytes::256>> = key} <- Keyword.fetch(opts, :key) do
      {:ok, %__MODULE__{path: path, key: key}}
    else
      _missing -> {:error, :path_and_32_byte_key_required}
    end
  end

  @impl Telixir.Storage
  def load(%{path: path, key: key}), do: read(path, key, aads(@aad, @v1_aad, path))

  @impl Telixir.Storage
  def save(%{path: path, key: key}, data), do: write(path, key, aad(@aad, path), data)

  @doc """
  Like `save/1`, without waiting for the disk (no fsync): for the client's periodic saves of
  where it left off in updates, every 5 s while updates come in. The temporary file and the
  rename still keep a crash from leaving half a file; a power loss may cost the last position,
  which the client catches up on from Telegram.
  """
  @impl Telixir.Storage
  def save_progress(%{path: path, key: key}, data),
    do: write(path, key, aad(@aad, path), data, :unsynced)

  @impl Telixir.Storage
  def load_peers(storage) do
    with {:ok, peers} <- read_peers(storage), do: {:ok, Map.values(peers)}
  end

  @impl Telixir.Storage
  def put_peers(%{path: path, key: key} = storage, changed) do
    with {:ok, peers} <- read_peers(storage) do
      merged = Enum.reduce(changed, peers, &Map.put(&2, {&1.type, &1.id}, &1))
      write(path <> ".peers", key, aad(@peers_aad, path), merged)
    end
  end

  @impl Telixir.Storage
  # The path comes from the application's configuration, not from users.
  # sobelow_skip ["Traversal.FileModule"]
  def clear_peers(%{path: path}) do
    case File.rm(path <> ".peers") do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_peers(%{path: path, key: key}) do
    case read(path <> ".peers", key, aads(@peers_aad, @v1_peers_aad, path)) do
      {:ok, nil} -> {:ok, %{}}
      other -> other
    end
  end

  # Both peers and session use the session file's name, so neither can stand in for another
  # account's.
  defp aad(prefix, path), do: prefix <> Path.basename(path)

  defp aads(prefix, v1, path), do: [aad(prefix, path), v1]

  # The path comes from the application's configuration, not from users.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path, key, aads) do
    case File.read(path) do
      {:ok, contents} -> open(contents, key, aads)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # The current format first; a file it can't open may be in the older one.
  defp open(contents, key, [aad]), do: Sealed.open(contents, key, aad)

  defp open(contents, key, [aad | older]) do
    case Sealed.open(contents, key, aad) do
      {:error, :decrypt_failed} -> open(contents, key, older)
      opened -> opened
    end
  end

  # The path comes from the application's configuration, not from users. Raw mode: the
  # sealed bytes go to the file without an I/O server in between.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(path, key, aad, term, sync \\ :synced) do
    temporary = temporary(path)
    sealed = Sealed.seal(term, key, aad)

    with {:ok, device} <- File.open(temporary, [:write, :exclusive, :binary, :raw]) do
      written = write_owner_only(device, temporary, sealed, sync)
      closed = File.close(device)
      renamed = with :ok <- written, :ok <- closed, do: File.rename(temporary, path)
      kept(renamed, temporary)
    end
  end

  # A random name, so no two writers (a crashed client's last peer save and its restart's)
  # share it, and nobody can plant it in advance.
  defp temporary(path) do
    bytes = :crypto.strong_rand_bytes(6)
    random = Base.url_encode64(bytes, padding: false)
    path <> "." <> random <> ".tmp"
  end

  defp kept(:ok, _temporary), do: :ok

  # sobelow_skip ["Traversal.FileModule"]
  defp kept(error, temporary) do
    _removed = File.rm(temporary)
    error
  end

  # Owner-only before any byte goes in, and (synced) on disk before the rename makes it the
  # session.
  defp write_owner_only(device, temporary, sealed, sync) do
    with :ok <- owner_only(temporary),
         :ok <- :file.write(device, sealed),
         do: synced(device, sync)
  end

  defp synced(device, :synced), do: :file.sync(device)
  defp synced(_device, :unsynced), do: :ok

  # Windows has no Unix modes (chmod only toggles read-only there), and volumes without them
  # refuse chmod even on a file of ours (this one is new and exclusive): neither is an error.
  # sobelow_skip ["Traversal.FileModule"]
  defp owner_only(path) do
    changed = File.chmod(path, 0o600)

    case {changed, :os.type()} do
      {:ok, _os} -> :ok
      {{:error, _reason}, {:win32, _name}} -> :ok
      {{:error, reason}, _os} when reason in [:eperm, :enotsup] -> :ok
      {{:error, reason}, _os} -> {:error, reason}
    end
  end
end
