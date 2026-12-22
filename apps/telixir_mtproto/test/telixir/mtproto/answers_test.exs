defmodule Telixir.MTProto.AnswersTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Session.Answers

  @pending %{8 => :request}

  test "asked for at once, then after 5 and 10 s, and given up 20 s after the third time" do
    {:new, wanted} = Answers.want(%{}, 77, 8, 0)
    assert {[77], once, 5_000} = Answers.due(wanted, @pending, 0)
    assert {[], ^once, 1} = Answers.due(once, @pending, 4_999)
    assert {[77], twice, 10_000} = Answers.due(once, @pending, 5_000)
    assert {[77], thrice, 20_000} = Answers.due(twice, @pending, 15_000)
    assert {[], left, nil} = Answers.due(thrice, @pending, 35_000)
    assert left == %{}
  end

  test "an answer waited for already isn't asked for again when the server repeats itself" do
    {:new, wanted} = Answers.want(%{}, 77, 8, 0)
    {[77], asked, _wait} = Answers.due(wanted, @pending, 0)
    assert Answers.want(asked, 77, 8, 1) == :known
    assert {[], ^asked, 4_999} = Answers.due(asked, @pending, 1)
  end

  test "dropped once its request is gone; a message that isn't an answer has none" do
    {:new, wanted} = Answers.want(%{}, 77, 8, 0)
    assert Answers.due(wanted, %{}, 0) == {[], %{}, nil}

    {:new, unasked} = Answers.want(%{}, 79, nil, 0)
    assert {[79], _left, 5_000} = Answers.due(unasked, %{}, 0)
  end

  test "several at once: in order, and the nearest time is the next look" do
    {:new, first} = Answers.want(%{}, 81, nil, 0)
    {[81], asked, 5_000} = Answers.due(first, %{}, 0)
    {:new, both} = Answers.want(asked, 77, nil, 1_000)
    assert {[77], left, 4_000} = Answers.due(both, %{}, 1_000)
    assert {[77, 81], _left, 10_000} = Answers.due(left, %{}, 6_000)
  end

  test "at most 1,024 are waited for" do
    full = Map.new(1..1_024, &{&1 * 2 + 1, {nil, 1, 5_000}})
    assert Answers.want(full, 9_999, nil, 0) == :known
  end
end
