defmodule Telixir.Storage.FileTest do
  # The file storage's format and file handling: names bound into the encryption, the old
  # format still read, owner-only files flushed before the rename.
  use ExUnit.Case, async: true

  alias Telixir.Client.Sealed
  alias Telixir.Storage
  alias Telixir.Storage.Data
  alias Telixir.Storage.Memory
  alias Telixir.Storage.Peer

  @moduletag :tmp_dir

  test "a round trip writes no temporary file behind", %{tmp_dir: dir} do
    path = Path.join(dir, "agent.session")
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))
    data = %Data{dc: 2, user_id: 7}

    assert Telixir.Storage.File.save(storage, data) == :ok
    assert Telixir.Storage.File.load(storage) == {:ok, data}
    assert File.ls!(dir) == ["agent.session"]
    assert_owner_only(path)
  end

  test "a file copied over another account's, with the same key, doesn't load", %{
    tmp_dir: dir
  } do
    key = :crypto.strong_rand_bytes(32)
    first = Path.join(dir, "first.session")
    second = Path.join(dir, "second.session")
    {:ok, one} = Telixir.Storage.File.init(path: first, key: key)
    {:ok, other} = Telixir.Storage.File.init(path: second, key: key)
    :ok = Telixir.Storage.File.save(one, %Data{dc: 2, user_id: 1})
    :ok = Telixir.Storage.File.put_peers(one, [peer()])
    :ok = Telixir.Storage.File.save(other, %Data{dc: 2, user_id: 2})

    File.cp!(first, second)
    File.cp!(first <> ".peers", second <> ".peers")

    assert Telixir.Storage.File.load(other) == {:error, :decrypt_failed}
    assert Telixir.Storage.File.load_peers(other) == {:error, :decrypt_failed}
    assert Telixir.Storage.File.load_peers(one) == {:ok, [peer()]}
  end

  test "a file in the first format still loads, and the next save rewrites it", %{
    tmp_dir: dir
  } do
    key = :crypto.strong_rand_bytes(32)
    path = Path.join(dir, "old.session")
    data = %Data{dc: 4, user_id: 9}
    v1 = Sealed.seal(data, key, "tg-storage-v1")
    File.write!(path, v1)
    v1_peers = Sealed.seal(%{{:user, 5} => peer()}, key, "tg-peers-v1")
    File.write!(path <> ".peers", v1_peers)
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: key)

    assert Telixir.Storage.File.load(storage) == {:ok, data}
    assert Telixir.Storage.File.load_peers(storage) == {:ok, [peer()]}

    :ok = Telixir.Storage.File.save(storage, data)
    contents = File.read!(path)
    assert Sealed.open(contents, key, "tg-storage-v1") == {:error, :decrypt_failed}
    assert Sealed.open(contents, key, "tg-storage-v2:old.session") == {:ok, data}
  end

  test "a wrong key fails in both formats", %{tmp_dir: dir} do
    path = Path.join(dir, "k.session")
    v1 = Sealed.seal(%Data{}, :crypto.strong_rand_bytes(32), "tg-storage-v1")
    File.write!(path, v1)
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))

    assert Telixir.Storage.File.load(storage) == {:error, :decrypt_failed}
  end

  test "a file planted at a temporary's old name is left alone; saves leave no temporary",
       %{tmp_dir: dir} do
    path = Path.join(dir, "crash.session")
    File.write!(path <> ".tmp", "planted")
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))

    assert Telixir.Storage.File.save(storage, %Data{dc: 1}) == :ok
    assert Telixir.Storage.File.put_peers(storage, [peer()]) == :ok
    assert Telixir.Storage.File.save(storage, %Data{dc: 2}) == :ok

    assert Telixir.Storage.File.load(storage) == {:ok, %Data{dc: 2}}
    assert File.read!(path <> ".tmp") == "planted"

    files = File.ls!(dir)
    assert Enum.sort(files) == ["crash.session", "crash.session.peers", "crash.session.tmp"]

    assert_owner_only(path)
  end

  test "save_progress/2 (no fsync) writes the same file, owner-only, with no temporary left",
       %{tmp_dir: dir} do
    path = Path.join(dir, "progress.session")
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))
    data = %Data{dc: 2, user_id: 7, updates: %{pts: 9, qts: 0, seq: 1, date: 5}}

    assert Storage.save_progress({Telixir.Storage.File, storage}, data) == :ok
    assert Telixir.Storage.File.load(storage) == {:ok, data}
    assert File.ls!(dir) == ["progress.session"]
    assert_owner_only(path)
  end

  test "a storage without save_progress/2 gets save/2" do
    {:ok, memory} = Memory.init([])
    data = %Data{dc: 4}

    assert Storage.save_progress({Memory, memory}, data) == :ok
    assert Memory.load(memory) == {:ok, data}
  end

  test "a failed save returns the error and removes its temporary", %{tmp_dir: dir} do
    # The rename can't replace a folder that has files in it.
    path = Path.join(dir, "taken.session")
    inside = Path.join(path, "inside")
    File.mkdir_p!(inside)
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: :crypto.strong_rand_bytes(32))

    assert {:error, _reason} = Telixir.Storage.File.save(storage, %Data{dc: 1})
    assert File.ls!(dir) == ["taken.session"]
  end

  defp peer, do: %Peer{type: :user, id: 5, access_hash: 77}

  # Windows has no Unix modes: the rest of each test still runs there.
  defp assert_owner_only(path) do
    case :os.type() do
      {:win32, _name} -> :ok
      _unix -> assert mode(path) == 0o600
    end
  end

  defp mode(path) do
    %File.Stat{mode: mode} = File.stat!(path)
    Bitwise.band(mode, 0o777)
  end
end
