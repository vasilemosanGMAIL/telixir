defmodule Telixir.Test.PacerTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.Pacer

  test "reservations are shared, atomic, and isolated by account and peer" do
    server = start_supervised!({Pacer, []})
    key = {:account, 7}
    assert GenServer.call(server, {:reserve, key, 60_000}) == 0

    waits =
      1..5
      |> Task.async_stream(fn _index -> GenServer.call(server, {:reserve, key, 60_000}) end)
      |> Enum.map(fn {:ok, wait} -> wait end)
      |> Enum.sort()

    for {wait, index} <- Enum.with_index(waits, 1) do
      assert wait <= index * 60_000
      assert wait >= index * 60_000 - 5_000
    end

    assert GenServer.call(server, {:reserve, {:other_account, 7}, 60_000}) == 0
    assert GenServer.call(server, {:reserve, {:account, 8}, 60_000}) == 0
  end

  test "a larger pace after a quiet minute still accounts for the previous send" do
    now = System.monotonic_time(:millisecond)
    key = {:account, 7}
    server = start_supervised!({Pacer, []})
    :sys.replace_state(server, fn _state -> %{key => now - 61_000} end)
    wait = GenServer.call(server, {:reserve, key, 120_000})
    assert wait > 58_000
    assert wait <= 59_000
  end

  test "shorter pacing and zero pacing do not impose a stale interval" do
    now = System.monotonic_time(:millisecond)
    key = {:account, 7}
    server = start_supervised!({Pacer, []})
    :sys.replace_state(server, fn _state -> %{key => now - 1_000} end)
    assert GenServer.call(server, {:reserve, key, 500}) == 0
    assert Pacer.wait(:unused, 0) == :ok
  end
end
