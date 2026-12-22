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

  test "all four packages were resolved by Hex from the local registry" do
    lock = Mix.Dep.Lock.read()
    version = lock |> Map.fetch!(:telixir_test) |> elem(2)

    for app <- [:telixir_tl, :telixir_mtproto, :telixir, :telixir_test] do
      assert {:hex, ^app, ^version, _checksum, _managers, _deps, "telixir_local", _outer} =
               Map.fetch!(lock, app)
    end
  end

  test "a bot conversation works using only the installed Hex packages", %{chat: chat} do
    send!(chat, "installed")
    assert_reply(chat, "Hex: installed")
  end
end

%{failures: failures} = ExUnit.run()
if failures > 0, do: System.halt(1)
