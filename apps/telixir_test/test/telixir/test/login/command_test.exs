defmodule Telixir.Test.Login.CommandTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Login.Command

  test "gives the command, and leaves the Mix environment to the user" do
    text = Command.text(:agent)
    assert text =~ "`mix telixir.login agent`, in the Mix environment of your choice"
    refute text =~ "MIX_ENV="
  end
end
