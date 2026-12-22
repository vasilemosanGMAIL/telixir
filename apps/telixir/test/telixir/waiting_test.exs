defmodule Telixir.WaitingTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Waiting

  test "waiting deadlines remove callers and release capacity" do
    state = %{waiting: %{}, config: %{max_pending: 1}}
    from = {self(), make_ref()}
    # Far enough ahead that a busy test run doesn't pass it before add/3 even runs.
    deadline = System.monotonic_time(:millisecond) + 200
    assert {:noreply, queued} = Waiting.add(state, from, deadline)

    assert {:reply, {:error, %Telixir.Error{type: :overloaded}}, ^queued} =
             Waiting.add(queued, from, :infinity)

    assert_receive {:wait_expired, ref}, 2_000
    assert %{waiting: waiting} = cleaned = Waiting.remove(queued, ref)
    assert waiting == %{}
    assert Waiting.remove(cleaned, ref) == cleaned
    assert {:noreply, next} = Waiting.add(cleaned, from, :infinity)
    assert %{waiting: %{}} = Waiting.ready(next, {:ok, :ready})
  end

  test "dead callers are monitored and can be removed" do
    caller =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    state = %{waiting: %{}, config: %{max_pending: 1}}
    {:noreply, queued} = Waiting.add(state, {caller, make_ref()}, :infinity)
    send(caller, :stop)
    assert_receive {:DOWN, ref, :process, ^caller, :normal}, 2_000
    assert %{waiting: waiting} = Waiting.remove(queued, ref)
    assert waiting == %{}
  end

  test "expired calls are rejected on arrival and on becoming ready" do
    from = {self(), make_ref()}
    state = %{waiting: %{}, config: %{max_pending: 1}}
    expired = System.monotonic_time(:millisecond) - 1

    assert {:reply, {:error, %Telixir.Error{type: :timeout}}, ^state} =
             Waiting.add(state, from, expired)

    {:noreply, queued} = Waiting.add(state, from, :infinity)
    [ref] = Map.keys(queued.waiting)
    expired_state = put_in(queued.waiting[ref].deadline, expired)
    Waiting.ready(expired_state, {:ok, :ready})
    {_pid, tag} = from
    assert_receive {^tag, {:error, %Telixir.Error{type: :timeout}}}
  end
end
