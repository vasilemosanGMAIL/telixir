defmodule Telixir.Client.StorageStringTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Sealed
  alias Telixir.Storage.Data
  alias Telixir.Storage.Peer

  @aad "tg-session-v1"

  defp session(data, key) do
    sealed = Sealed.seal(data, key, @aad)
    binary = IO.iodata_to_binary(sealed)
    Base.url_encode64(binary, padding: false)
  end

  test "starts from the session; saves stay in memory; peers aren't kept a second time" do
    key = :crypto.strong_rand_bytes(32)
    data = %Data{user_id: 42}
    {:ok, storage} = Telixir.Storage.String.init(session: session(data, key), key: key)
    string = {Telixir.Storage.String, storage}

    assert Telixir.Storage.String.load(storage) == {:ok, data}

    # The client's own cache holds peers while it runs: a copy here would never be read.
    ana = %Peer{type: :user, id: 7, access_hash: 70, usernames: ["ana"]}
    refute function_exported?(Telixir.Storage.String, :put_peers, 2)
    assert Telixir.Storage.put_peers(string, [ana]) == :ok
    assert Telixir.Storage.load_peers(string) == {:ok, []}
    assert Telixir.Storage.clear_peers(string) == :ok

    later = %Data{user_id: 42, dc: 4}
    assert Telixir.Storage.String.save(storage, later) == :ok
    assert Telixir.Storage.String.load(storage) == {:ok, later}
  end

  test "a key that isn't 32 bytes, or a session it can't open, is an error" do
    key = :crypto.strong_rand_bytes(32)
    session = session(%Data{user_id: 42}, key)
    short = binary_part(key, 0, 31)

    assert Telixir.Storage.String.init(session: session, key: short) ==
             {:error, :session_and_32_byte_key_required}

    assert Telixir.Storage.String.init(key: key) == {:error, :session_and_32_byte_key_required}

    other = :crypto.strong_rand_bytes(32)
    assert Telixir.Storage.String.init(session: session, key: other) == {:error, :decrypt_failed}

    not_data = session(%{not: :data}, key)
    assert Telixir.Storage.String.init(session: not_data, key: key) == {:error, :invalid_data}
  end
end
