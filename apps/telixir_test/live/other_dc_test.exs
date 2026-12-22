defmodule LiveSuite.OtherDcTest do
  # Read-only: a photo from a large public channel, stored on a DC other than the account's
  # home DC. Nothing is sent and no channel is joined: reading a public channel's history needs
  # neither. It's the path the Saved Messages downloads don't take: the account's login carried
  # to another DC (auth.exportAuthorization, auth.importAuthorization), that DC's own session
  # and auth key, and on the next run, that saved key reused without importing again.
  #
  # Run the suite twice to see both: the line it prints says which happened. If no recent photo
  # in these channels is on another DC, it prints that it skipped, rather than passing quietly.
  use Telixir.Test.Case, async: false, chat: "me", account: :live, timeout: 30_000

  @channels ["telegram", "durov"]

  test "a photo from a public channel, stored on another DC", %{telixir_client: client} do
    home = client_state(client).data.dc

    case Enum.find_value(@channels, &photo_elsewhere(client, &1, home)) do
      nil ->
        IO.puts(
          "    skipped: no recent photo in @#{Enum.join(@channels, ", @")} is off DC #{home}"
        )

      {message, dc} ->
        saved? = Map.has_key?(client_state(client).data.auth_keys, dc)

        assert <<0xFF, 0xD8, _jpeg::binary>> = Telixir.download!(message, timeout: 120_000)
        assert Map.has_key?(client_state(client).dc_sessions, dc)

        how = if saved?, do: "reusing the key saved there", else: "new key, login imported"
        IO.puts("    downloaded a photo from DC #{dc} (home DC #{home}): #{how}")
    end
  end

  # The newest photo among the channel's last 50 messages that's stored off the home DC.
  defp photo_elsewhere(client, username, home) do
    client
    |> Telixir.stream_messages("@" <> username, limit: 50)
    |> Enum.find_value(fn
      %Telixir.Message{media: %Telixir.Photo{raw: %{dc_id: dc}}} = message when dc != home -> {message, dc}
      _other -> nil
    end)
  end

  # The client's own state, to see its home DC, saved keys and DC sessions: there's no public
  # API for those, and this suite checks exactly them.
  defp client_state(client) do
    {:ok, pid, _entry} = Telixir.Client.Lookup.lookup(client)
    :sys.get_state(pid)
  end
end
