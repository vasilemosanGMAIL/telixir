{:ok, _apps} = Application.ensure_all_started(:telixir_test)
ExUnit.start(autorun: false)

defmodule PackagedEcho do
  @moduledoc false
  use Telixir.Handler
  @impl Telixir.Handler
  def handle_message(message, _state), do: Telixir.reply(message, "Hex: " <> message.text)
end

defmodule PackageInstallationTest do
  @moduledoc false
  use Telixir.Test.Case, chat: "@packaged_echo", fake: [handlers: [PackagedEcho]]

  test "all four packages were resolved by Hex, at the version being released" do
    lock = Mix.Dep.Lock.read()
    version = System.fetch_env!("TELIXIR_VERSION")

    for app <- [:telixir_tl, :telixir_mtproto, :telixir, :telixir_test] do
      assert {:hex, ^app, ^version, _checksum, _managers, _deps, "hexpm", _outer} =
               Map.fetch!(lock, app)
    end
  end

  test "a bot conversation works using only the installed Hex packages", %{chat: chat} do
    send!(chat, "installed")
    assert_reply(chat, "Hex: installed")
  end

  if System.get_env("EQRCODE_VERSION") do
    # The same squares from every eqrcode version telixir_test accepts.
    test "a login's QR code is drawn" do
      url = "tg://login?token=AAAA"
      assert Telixir.Test.QR.available?()
      assert :erlang.phash2(Telixir.Test.QR.lines(url)) == 12_212_395
      assert url |> EQRCode.encode() |> EQRCode.svg() =~ "<svg"
    end
  else
    test "QR codes are optional" do
      refute Telixir.Test.QR.available?()
    end
  end
end

%{failures: failures} = ExUnit.run()
if failures > 0, do: System.halt(1)
