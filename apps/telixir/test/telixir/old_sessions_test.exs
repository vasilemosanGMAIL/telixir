defmodule Telixir.OldSessionsTest do
  # Sessions written by the releases before 0.2, with their own code (TG.*, MTProto.*): they
  # load without a new login, and saving them writes the current format and names.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.AuthKey
  alias Telixir.Storage
  alias Telixir.Storage.Data
  alias Telixir.Storage.Peer

  @moduletag :tmp_dir

  @fixture Path.expand("../fixtures/old_sessions.txt", __DIR__)
  @external_resource @fixture

  for format <- ["v1", "v2"] do
    test "a #{format} session file and its peers load, then save in the current format",
         %{tmp_dir: dir} do
      path = Path.join(dir, "agent.session")
      old = fixture(unquote(format), "session")
      File.write!(path, old)
      File.write!(path <> ".peers", fixture(unquote(format), "peers"))
      {:ok, storage} = Storage.File.init(path: path, key: key())

      assert Storage.File.load(storage) == {:ok, data()}
      assert Storage.File.load_peers(storage) == {:ok, [peer()]}
      # Reading alone leaves the file as it was, so the older release still opens it.
      assert File.read!(path) == old

      other = %Peer{type: :channel, id: 8, access_hash: 9}
      assert Storage.File.save(storage, data()) == :ok
      assert Storage.File.put_peers(storage, [other]) == :ok
      refute File.read!(path) == old

      assert Storage.File.load(storage) == {:ok, data()}
      {:ok, peers} = Storage.File.load_peers(storage)
      assert Enum.sort_by(peers, & &1.id) == [peer(), other]
    end
  end

  test "a session string from an older release opens" do
    string = line("v2", "string")

    assert Telixir.Session.parse(string, key: key()) == {:ok, data()}
    {:ok, storage} = Storage.String.init(session: string, key: key())
    assert Storage.String.load(storage) == {:ok, data()}
  end

  test "renaming an old v2 file still makes it unreadable", %{tmp_dir: dir} do
    path = Path.join(dir, "renamed.session")
    File.write!(path, fixture("v2", "session"))
    {:ok, storage} = Storage.File.init(path: path, key: key())

    assert Storage.File.load(storage) == {:error, :decrypt_failed}
  end

  defp data do
    auth_key =
      <<7>>
      |> :binary.copy(256)
      |> AuthKey.new()

    %Data{
      dc: 2,
      user_id: 42,
      addresses: %{2 => {{127, 0, 0, 1}, 443}},
      auth_keys: %{2 => %{auth_key: auth_key, server_salt: <<5::64>>, time_offset: 0}},
      updates: %{pts: 9, qts: 0, seq: 1, date: 5, channels: %{}}
    }
  end

  defp peer, do: %Peer{type: :user, id: 7, access_hash: 123, usernames: ["ana"]}

  defp key, do: :crypto.hash(:sha256, "telixir compatibility fixture")

  defp fixture(format, kind) do
    encoded = line(format, kind)
    Base.decode64!(encoded)
  end

  defp line(format, kind) do
    prefix = "#{format} #{kind} "

    @fixture
    |> File.stream!()
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, prefix), do: value(line, prefix)
    end)
  end

  defp value(line, prefix) do
    line
    |> String.replace_prefix(prefix, "")
    |> String.trim()
  end
end
