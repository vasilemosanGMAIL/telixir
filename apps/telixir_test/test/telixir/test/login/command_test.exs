defmodule Telixir.Test.Login.CommandTest do
  # Not async: it changes the Mix environment, which every test shares.
  use ExUnit.Case, async: false

  alias Telixir.Test.Login.Command

  test "names the Mix environment that's running" do
    env = Mix.env()
    on_exit(fn -> Mix.env(env) end)
    assert Command.text(:agent) == "MIX_ENV=#{env} mix telixir.login agent"
    Mix.env(:dev)
    assert Command.text(:agent) == "MIX_ENV=dev mix telixir.login agent"
  end
end
