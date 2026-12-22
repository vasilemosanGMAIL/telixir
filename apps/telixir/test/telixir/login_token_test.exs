defmodule Telixir.LoginTokenTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.LoginToken
  alias Telixir.TL.Api
  alias Telixir.TL.Defaults

  @login_token %{_: :updateLoginToken}
  @other %{_: :updateDcOptions, dc_options: []}

  test "updateLoginToken in updateShort, updates or updatesCombined" do
    assert token?(%{_: :updateShort, update: @login_token, date: 0})

    for name <- [:updates, :updatesCombined] do
      assert token?(Defaults.object(name, updates: [@other, @login_token]))
    end
  end

  test "other updates, the constructor bytes inside other data, and undecodable bytes" do
    refute token?(%{_: :updateShort, update: @other, date: 0})

    # The constructor's bytes inside a text: the byte match hits, the decode says no.
    notification = %{
      _: :updateServiceNotification,
      type: "x",
      message: <<0x564FE691::little-32>> <> "abcdefgh",
      media: %{_: :messageMediaEmpty},
      entities: []
    }

    refute token?(%{_: :updateShort, update: notification, date: 0})
    refute LoginToken.update?(<<0x564FE691::little-32, 1, 2, 3, 0xFFFFFFFF::32>>)
  end

  defp token?(object) do
    object
    |> Api.encode()
    |> IO.iodata_to_binary()
    |> LoginToken.update?()
  end
end
