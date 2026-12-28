defmodule Telixir.Test.TimeProfile.ReportTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.TimeProfile.Report

  test "what overlaps counts once, for the first of its kinds, inside the window" do
    spans = [
      # Before the window, and into it.
      {:pace, -500, 100},
      {:pace, 200, 400},
      # A request made while another process paces, then on its own.
      {:request, 300, 1_000},
      # A flood wait is inside its request.
      {:flood, 500, 700},
      # Past the window's end.
      {:request, 1_900, 5_000},
      {:flood, 3_000, 4_000}
    ]

    assert Report.parts({0, 2_000}, spans) ==
             %{total: 2_000, pace: 300, flood: 200, request: 500, rest: 1_000}

    assert Report.parts({0, 10}, []) == %{total: 10, pace: 0, flood: 0, request: 0, rest: 10}
  end

  test "the report" do
    entries = [{:setup, "A (module setup)", 0, s(2)}, {:test, "A test one", s(2), s(10)}]

    spans = [
      {:pace, s(2), s(7)},
      {:pace, s(7), s(7)},
      {:flood, s(8), s(9)},
      {:request, s(7), s(9)}
    ]

    assert Report.text([{0, s(10)}], entries, spans) == """

           Time profile of 1 live test: 10.0 s
             pacing                    5.0 s  50%  (2 sends)
             FLOOD_WAIT                1.0 s  10%  (1 wait)
             requests to Telegram      1.0 s  10%  (1 request)
             the bot and the tests     3.0 s  30%

           The slowest, with their pacing and FLOOD_WAIT:
                8.0 s  (5.0 s + 1.0 s)  A test one
                2.0 s  (0.0 s + 0.0 s)  A (module setup)\
           """
  end

  defp s(seconds), do: System.convert_time_unit(seconds, :second, :native)
end
