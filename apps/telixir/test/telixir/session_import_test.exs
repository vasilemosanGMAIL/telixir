defmodule Telixir.SessionImportTest do
  # Telixir.Session.from_string/2: Telethon's and Pyrogram's session strings, built here byte for
  # byte as those libraries pack them, and an imported session that logs in without a login.
  use ExUnit.Case, async: true

  alias Telixir.Client.Client
  alias Telixir.MTProto.FakeServer

  @key :crypto.strong_rand_bytes(256)
  @phone "+99966 2 1234"
  @code "22222"

  describe "Telethon" do
    test "an IPv4 and an IPv6 StringSession" do
      v4 = telethon(<<4, 149, 154, 167, 91, 443::16>>)
      assert {:ok, data} = Telixir.Session.from_string(v4, from: :telethon, user_id: 42)
      assert %Telixir.Storage.Data{dc: 4, user_id: 42, test: false} = data
      assert data.addresses == %{4 => {{149, 154, 167, 91}, 443}}

      assert %{4 => %{auth_key: %Telixir.MTProto.AuthKey{key: @key}, server_salt: <<0::64>>}} =
               data.auth_keys

      ip6 = <<0x2001::16, 0x67C::16, 0x4E8::16, 0xF004::16, 0::48, 0xA::16>>
      v6 = telethon(<<4>> <> ip6 <> <<443::16>>)

      assert {:ok, data} =
               Telixir.Session.from_string(v6, from: :telethon, user_id: 42, test: true)

      assert data.addresses == %{4 => {{0x2001, 0x67C, 0x4E8, 0xF004, 0, 0, 0, 0xA}, 443}}
      assert data.test
    end

    test "a known DC is reached at Telegram's address, unless the string is trusted" do
      elsewhere = telethon(<<4, 10, 0, 0, 9, 443::16>>)

      assert {:ok, %{addresses: %{4 => {{149, 154, 167, 91}, 443}}}} =
               Telixir.Session.from_string(elsewhere, from: :telethon, user_id: 42)

      trusted = [from: :telethon, user_id: 42, trust_address: true]

      assert {:ok, %{addresses: %{4 => {{10, 0, 0, 9}, 443}}}} =
               Telixir.Session.from_string(elsewhere, trusted)

      # A DC with no known address keeps the string's.
      unknown = telethon(<<9, 10, 0, 0, 9, 443::16>>)

      assert {:ok, %{addresses: %{9 => {{10, 0, 0, 9}, 443}}}} =
               Telixir.Session.from_string(unknown, from: :telethon, user_id: 42)
    end

    test "bad strings, and the user id it needs" do
      good = telethon(<<4, 149, 154, 167, 91, 443::16>>)

      for bad <- [
            "2" <> String.slice(good, 1..-1//1),
            "1not base64!",
            "1" <> Base.url_encode64("short")
          ] do
        assert {:error, %Telixir.Error{type: :invalid_session}} =
                 Telixir.Session.from_string(bad, from: :telethon, user_id: 1)
      end

      assert_raise ArgumentError, ~r/needs :user_id/, fn ->
        Telixir.Session.from_string(good, from: :telethon)
      end

      assert_raise ArgumentError, ~r/:from must be/, fn ->
        Telixir.Session.from_string(good, from: :x)
      end
    end
  end

  describe "Pyrogram" do
    test "the current format and both older ones" do
      current = pyrogram(<<4, 12_345::32, 0>> <> @key <> <<42::64, 0>>)
      old32 = pyrogram(<<4, 0>> <> @key <> <<42::32, 0>>)
      old64 = pyrogram(<<4, 0>> <> @key <> <<42::64, 1>>)

      assert {String.length(old32), String.length(old64), String.length(current)} ==
               {351, 356, 362}

      for string <- [current, old32, old64] do
        assert {:ok, data} = Telixir.Session.from_string(string, from: :pyrogram)
        assert %Telixir.Storage.Data{dc: 4, user_id: 42, test: false} = data
        assert data.addresses == %{4 => {{149, 154, 167, 91}, 443}}
        assert %{4 => %{auth_key: %Telixir.MTProto.AuthKey{key: @key}}} = data.auth_keys
      end
    end

    test "a test-DC session, a DC without an address, a bad string" do
      test_dc = pyrogram(<<2, 1::32, 1>> <> @key <> <<42::64, 0>>)

      assert {:ok,
              %Telixir.Storage.Data{test: true, addresses: %{2 => {{149, 154, 167, 40}, 443}}}} =
               Telixir.Session.from_string(test_dc, from: :pyrogram)

      unknown = pyrogram(<<9, 1::32, 0>> <> @key <> <<42::64, 0>>)

      assert {:error, %Telixir.Error{type: :unknown_dc}} =
               Telixir.Session.from_string(unknown, from: :pyrogram)

      assert {:error, %Telixir.Error{type: :invalid_session}} =
               Telixir.Session.from_string("abc", from: :pyrogram)

      assert {:error, %Telixir.Error{type: :invalid_session}} =
               Telixir.Session.from_string("!!", from: :pyrogram)

      assert_raise Telixir.Error, ~r/not a session string/, fn ->
        Telixir.Session.from_string!("abc", from: :pyrogram)
      end
    end
  end

  test "an imported session starts logged in, with no login" do
    fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
    first = start_client(fake, [])
    assert {:ok, %Telixir.User{id: 42}} = Telixir.login(first, phone: @phone, code: @code)

    # The auth key as Telethon would have it, with the fake's address.
    {:ok, %Telixir.Storage.Data{dc: dc, auth_keys: keys}} =
      Client.session_data(first)

    %{auth_key: %Telixir.MTProto.AuthKey{key: auth_key}} = Map.fetch!(keys, dc)
    string = telethon(<<dc, 127, 0, 0, 1, fake.port::16>>, auth_key)

    import = [from: :telethon, user_id: 42, test: true, trust_address: true]
    assert {:ok, data} = Telixir.Session.from_string(string, import)
    key = :crypto.strong_rand_bytes(32)
    assert {:ok, session} = Telixir.Session.seal(data, key: key)
    assert {:ok, %Telixir.Storage.Data{user_id: 42}} = Telixir.Session.parse(session, key: key)

    second = start_client(fake, storage: {Telixir.Storage.String, session: session, key: key})
    assert Telixir.authorized?(second)
    assert {:ok, %Telixir.User{id: 42}} = Telixir.me(second, refresh: true)

    assert_raise ArgumentError, ~r/needs :key/, fn -> Telixir.Session.seal(data, key: "short") end
  end

  defp telethon(head, key \\ @key), do: "1" <> Base.url_encode64(head <> key)

  defp pyrogram(binary), do: Base.url_encode64(binary, padding: false)

  defp start_client(fake, extra) do
    name = {:session_import_test, make_ref()}

    opts =
      Keyword.merge(
        [
          name: name,
          api_id: 1,
          api_hash: "test-hash",
          test: true,
          dc: {2, {127, 0, 0, 1}, fake.port},
          rsa_keys: [FakeServer.rsa().public]
        ],
        extra
      )

    {:ok, _pid} = start_supervised({Telixir, opts}, id: name)
    name
  end
end
