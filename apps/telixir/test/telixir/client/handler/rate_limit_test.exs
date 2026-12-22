defmodule Telixir.Client.Handler.RateLimitTest do
  use ExUnit.Case, async: true

  alias Telixir.Client.Handler.RateLimit

  test "counts each sender in fixed windows" do
    limit = {2, 100}
    assert {:ok, limits} = RateLimit.check(%{}, 7, limit, 0)
    assert {:ok, limits} = RateLimit.check(limits, 7, limit, 50)
    assert :limited = RateLimit.check(limits, 7, limit, 99)
    assert {:ok, %{8 => {99, 1}}} = RateLimit.check(limits, 8, limit, 99)
    assert {:ok, %{7 => {100, 1}}} = RateLimit.check(limits, 7, limit, 100)
  end

  test "drops ended windows once many senders are kept" do
    old = Map.new(1..1_001, &{&1, {0, 1}})
    assert {:ok, limits} = RateLimit.check(old, 5_000, {1, 100}, 500)
    assert limits == %{5_000 => {500, 1}}

    fresh = Map.new(1..1_001, &{&1, {450, 1}})
    assert {:ok, kept} = RateLimit.check(fresh, 5_000, {1, 100}, 500)
    assert map_size(kept) == 1_002
  end
end
