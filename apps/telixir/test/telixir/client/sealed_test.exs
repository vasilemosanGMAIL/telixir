defmodule Telixir.Client.SealedTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Sealed
  alias Telixir.MTProto.AuthKey
  alias Telixir.Storage.Data
  alias Telixir.Storage.Peer

  test "pre-0.2 session and peer structs become current structs after authenticated decoding" do
    key = :crypto.strong_rand_bytes(32)

    auth =
      <<1>>
      |> :binary.copy(256)
      |> AuthKey.new()

    data = %Data{dc: 2, user_id: 42, auth_keys: %{2 => %{auth_key: auth}}}
    peer = %Peer{type: :user, id: 7, access_hash: 123}

    legacy_auth = Map.put(auth, :__struct__, :"Elixir.MTProto.AuthKey")

    legacy_data =
      data
      |> Map.put(:__struct__, :"Elixir.TG.Storage.Data")
      |> Map.put(:auth_keys, %{2 => %{auth_key: legacy_auth}})

    legacy_peer = Map.put(peer, :__struct__, :"Elixir.TG.Storage.Peer")
    stored = {legacy_data, [legacy_peer]}

    sealed =
      stored
      |> Sealed.seal(key, "migration-test")
      |> IO.iodata_to_binary()

    assert Sealed.open(sealed, key, "migration-test") == {:ok, {data, [peer]}}
  end

  test "unknown struct names and ordinary nested terms retain their values" do
    key = :crypto.strong_rand_bytes(32)

    term =
      {%{__struct__: __MODULE__, payload: [nil, 1, "unchanged"]}, %{dc: 2}, [:head | :tail]}

    sealed =
      term
      |> Sealed.seal(key, "migration-test")
      |> IO.iodata_to_binary()

    assert Sealed.open(sealed, key, "migration-test") == {:ok, term}
  end

  test "an old module's name that's only text changes nothing" do
    key = :crypto.strong_rand_bytes(32)
    term = %{%Peer{type: :user, id: 7, access_hash: 1} | usernames: ["Elixir.TG.Storage.Peer"]}

    sealed =
      term
      |> Sealed.seal(key, "migration-test")
      |> IO.iodata_to_binary()

    assert Sealed.open(sealed, key, "migration-test") == {:ok, term}
  end

  test "legacy data still requires the original key and authenticated context" do
    key = :crypto.strong_rand_bytes(32)
    legacy = Map.put(%Data{dc: 2}, :__struct__, :"Elixir.TG.Storage.Data")

    sealed =
      legacy
      |> Sealed.seal(key, "migration-test")
      |> IO.iodata_to_binary()

    assert Sealed.open(sealed, :crypto.strong_rand_bytes(32), "migration-test") ==
             {:error, :decrypt_failed}

    assert Sealed.open(sealed, key, "another-path") == {:error, :decrypt_failed}
  end
end
