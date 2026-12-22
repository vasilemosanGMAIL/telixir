defmodule Telixir.Client.Updates.HeldTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Updates.Held

  doctest Telixir.Client.Updates.Held

  test "items come out in arrival order, then :empty" do
    held =
      Enum.reduce(1..3, Held.new(), fn n, acc -> Held.push(acc, {:object, %{n: n}}) end)

    assert {{:object, %{n: 1}}, rest} = Held.pop(held)
    assert {{:object, %{n: 2}}, rest} = Held.pop(rest)
    assert {{:object, %{n: 3}}, rest} = Held.pop(rest)
    assert Held.pop(rest) == :empty
    assert rest == Held.new()
  end

  test "past the cap, what was held becomes one :lost, and holding goes on" do
    full = Enum.reduce(1..3, Held.new(), fn n, acc -> Held.push(acc, {:object, %{n: n}}, 3) end)
    assert {3, _queue} = full

    overflowed = Held.push(full, {:object, %{n: 4}}, 3)
    assert {1, _queue} = overflowed

    after_lost = Held.push(overflowed, {:object, %{n: 5}}, 3)
    assert {:lost, rest} = Held.pop(after_lost)
    assert {{:object, %{n: 5}}, empty} = Held.pop(rest)
    assert Held.pop(empty) == :empty
  end

  test "a batch weighs 1 plus its updates, users and chats; popping gives the weight back" do
    batch = %{_: :updates, updates: [1, 2, 3], users: [4, 5], chats: [6]}
    held = Held.push(Held.new(), {:object, batch}, 10)
    assert {7, _queue} = held

    # 7 + 7 is past 10: both go for one :lost.
    assert {1, _queue} = Held.push(held, {:object, batch}, 10)

    short = Held.push(held, {:object, %{_: :updateShort, update: %{}}}, 10)
    assert {8, _queue} = short
    assert {{:object, ^batch}, {1, _rest}} = Held.pop(short)
  end

  test "one batch heavier than the cap is held as :lost at once" do
    batch = %{_: :updates, updates: Enum.to_list(1..20), users: [], chats: []}
    assert {1, queue} = Held.push(Held.new(), {:object, batch}, 10)
    assert :queue.to_list(queue) == [:lost]
  end

  test "the default cap is 10,000" do
    full = Enum.reduce(1..10_000, Held.new(), fn n, acc -> Held.push(acc, {:object, %{n: n}}) end)
    assert {10_000, _queue} = full
    assert {1, _queue} = Held.push(full, :lost)
  end
end
