defmodule Telixir.MTProto.SaltsTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session.Salts
  alias Telixir.TL.MTProto

  doctest Telixir.MTProto.Session.Salts

  @hour 3_600

  describe "plan/2" do
    test "the valid salt now; switches chained, each after the gap between starts; then a fetch" do
      salts = [salt(1, -100), salt(2, @hour - 100), salt(3, 2 * @hour - 100)]

      assert {1, [{{:timeout, :salts}, first, {:switch, 2, second}}]} = Salts.plan(0, salts)
      assert first == (@hour - 100) * 1_000 + 2_000
      assert {{:timeout, :salts}, gap, {:switch, 3, last}} = second
      assert gap == @hour * 1_000
      assert last == {{:timeout, :salts}, 0, :fetch}
    end

    test "order doesn't matter; of two valid salts, the one that started last" do
      salts = [salt(3, 2 * @hour), salt(2, -10), salt(1, -1_000)]
      assert {2, [{{:timeout, :salts}, _ms, {:switch, 3, _next}}]} = Salts.plan(0, salts)
    end

    test "a salt valid from exactly now is used now; one that ended isn't" do
      assert {7, _timer} = Salts.plan(0, [salt(7, 0)])
      assert {nil, _timer} = Salts.plan(0, [%{valid_since: -@hour, valid_until: 0, salt: 7}])
    end

    test "nothing valid yet: no salt now, the first switch when it starts" do
      assert {nil, [{{:timeout, :salts}, 12_000, {:switch, 5, _next}}]} =
               Salts.plan(0, [salt(5, 10)])
    end

    test "salts that start together switch at once" do
      assert {nil, [{_name, _ms, {:switch, 1, {{:timeout, :salts}, 0, {:switch, 2, _fetch}}}}]} =
               Salts.plan(0, [salt(1, 5), salt(2, 5)])
    end

    test "nothing to come: ask again a minute before the current salt ends" do
      assert {1, [{{:timeout, :salts}, ms, :fetch}]} = Salts.plan(0, [salt(1, -100)])
      assert ms == (@hour - 100 - 60) * 1_000
      assert {1, [{{:timeout, :salts}, 0, :fetch}]} = Salts.plan(0, [salt(1, 30 - @hour)])
    end

    test "an empty answer: ask again in an hour" do
      assert Salts.plan(0, []) == {nil, [{{:timeout, :salts}, 3_600_000, :fetch}]}
    end
  end

  test "the request asks for 32 salts" do
    body = IO.iodata_to_binary(Service.future_salts())
    assert MTProto.decode!(body) == %{_: :get_future_salts, num: 32}
  end

  defp salt(salt, since), do: %{valid_since: since, valid_until: since + @hour, salt: salt}
end
