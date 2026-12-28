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

  test "each paced wait emits an event with its duration, and pace 0 none" do
    account = make_ref()
    key = {account, 7}
    event = [:telixir_test, :pace, :stop]
    handler = {__MODULE__, account}
    :ok = :telemetry.attach(handler, event, &__MODULE__.forward/4, {self(), account})
    on_exit(fn -> :telemetry.detach(handler) end)

    assert Pacer.wait(key, 100) == :ok
    assert_receive {:paced, ^event, %{duration: _first}, %{account: ^account, pace: 100}}

    # Its slot is 100 ms after the first one's, a few ms of which have gone by.
    now = System.monotonic_time(:millisecond)
    reservations = :sys.get_state(Pacer)
    slot = Map.fetch!(reservations, key) + 100
    assert Pacer.wait(key, 100) == :ok
    assert_receive {:paced, ^event, %{duration: second}, metadata}
    assert System.convert_time_unit(second, :native, :millisecond) >= slot - now - 5
    assert metadata == %{account: account, pace: 100}

    assert Pacer.wait(key, 0) == :ok
    refute_receive {:paced, _event, _measurements, _metadata}
  end

  # Other modules' tests pace too: only this test's account is forwarded.
  @doc false
  @spec forward([atom()], map(), map(), {pid(), reference()}) :: :ok
  def forward(event, measurements, %{account: account} = metadata, {pid, account}) do
    send(pid, {:paced, event, measurements, metadata})
    :ok
  end

  def forward(_event, _measurements, _metadata, _config), do: :ok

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
    assert Pacer.wait(nil, 0) == :ok
  end
end
