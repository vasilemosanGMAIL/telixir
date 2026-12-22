defmodule Telixir.UpdatesBoxTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Telixir.Client.Updates.Box

  doctest Telixir.Client.Updates.Box

  # A run of single-step items numbered start+1..start+n, e.g. pts updates with pts_count 1.
  defp items(start, n), do: Enum.map(1..n, &(start + &1))

  property "any order, with duplicates, applies every item exactly once and in order" do
    check all start <- integer(0..1_000),
              n <- integer(1..60),
              order <- shuffled(items(start, n)),
              extra <- list_of(member_of(items(start, n)), max_length: 20) do
      pushes = Enum.shuffle(order ++ extra)

      {applied, box} =
        Enum.reduce(pushes, {[], Box.new(start)}, fn number, {acc, box} ->
          {now, next} = Box.push(box, number, 1, number)
          {acc ++ now, next}
        end)

      assert applied == items(start, n)
      assert box.local == start + n
      refute Box.gap?(box)
    end
  end

  property "items covering several steps (pts_count > 1) apply once their start is reached" do
    check all start <- integer(0..1_000),
              counts <- list_of(integer(1..5), min_length: 1, max_length: 30) do
      # Consecutive items: each starts where the previous one ended.
      {numbered, _end} =
        Enum.map_reduce(counts, start, fn count, at -> {{at + count, count}, at + count} end)

      {applied, box} =
        numbered
        |> Enum.shuffle()
        |> Enum.reduce({[], Box.new(start)}, fn {number, count}, {acc, box} ->
          {now, next} = Box.push(box, number, count, number)
          {acc ++ now, next}
        end)

      assert applied == Enum.map(numbered, &elem(&1, 0))
      assert box.local == start + Enum.sum(counts)
    end
  end

  test "a gap stays pending until reset; reset drops what it covers and applies the rest" do
    empty = Box.new(10)
    {[], waiting} = Box.push(empty, 13, 1, :c)
    {[], two_waiting} = Box.push(waiting, 15, 1, :e)
    assert Box.gap?(two_waiting)

    # The difference brought 11..13: :c is covered, :e still waits for 14.
    {[], reset} = Box.reset(two_waiting, 13)
    assert reset.local == 13
    assert Box.gap?(reset)

    {[:d, :e], filled} = Box.push(reset, 14, 1, :d)
    assert filled.local == 15
    refute Box.gap?(filled)
  end

  test "a reset past every pending item clears the gap; pts_count 0 applies at local" do
    empty = Box.new(10)
    {[], waiting} = Box.push(empty, 12, 1, :b)
    {[], reset} = Box.reset(waiting, 20)
    refute Box.gap?(reset)
    assert {[:same], %Box{local: 20}} = Box.push(reset, 20, 0, :same)
    assert {[], %Box{local: 20}} = Box.push(reset, 19, 0, :old)
  end

  test "the first item pending at a start wins" do
    empty = Box.new(0)
    {[], first} = Box.push(empty, 2, 1, :first)
    {[], second} = Box.push(first, 2, 1, :second)
    assert {[:a, :first], _box} = Box.push(second, 1, 1, :a)
  end

  defp shuffled(list) do
    list
    |> constant()
    |> map(&Enum.shuffle/1)
  end
end
