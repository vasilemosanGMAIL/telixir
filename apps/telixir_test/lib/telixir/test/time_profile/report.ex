defmodule Telixir.Test.TimeProfile.Report do
  @moduledoc false

  # Works on intervals, in native time units. A moment that's in several kinds of span (a client
  # asks for updates while a test waits for its turn) counts for the first of them: pacing,
  # FLOOD_WAIT (which is inside its request's span), requests.

  @slowest 10

  @type window :: {from :: integer(), to :: integer()}
  @type entry :: {:setup | :test, label :: String.t(), from :: integer(), to :: integer()}
  @type span :: {:pace | :flood | :request, from :: integer(), to :: integer()}

  @doc "The report of the live modules' windows, their tests and setups, and the spans seen."
  @spec text([window(), ...], [entry()], [span()]) :: String.t()
  def text(modules, entries, spans) do
    parts = Enum.map(modules, &parts(&1, spans))
    count = Enum.count(entries, &(elem(&1, 0) == :test))
    total = sum(parts, :total)
    row = &row(&1, sum(parts, &2), total, &3)

    Enum.join(
      [
        "\nTime profile of #{count} live #{plural(count, "test")}: #{seconds(total)}",
        row.("pacing", :pace, count(modules, spans, :pace, "send")),
        row.("FLOOD_WAIT", :flood, count(modules, spans, :flood, "wait")),
        row.("requests to Telegram", :request, count(modules, spans, :request, "request")),
        row.("the bot and the tests", :rest, ""),
        "\nThe slowest, with their pacing and FLOOD_WAIT:"
        | slowest(entries, spans)
      ],
      "\n"
    )
  end

  @doc "How long `window` is, and how much of it went to each kind of span and to the rest."
  @spec parts(window(), [span()]) :: %{
          total: integer(),
          pace: integer(),
          flood: integer(),
          request: integer(),
          rest: integer()
        }
  def parts({from, to} = window, spans) do
    pace = covered(window, spans, [:pace])
    waits = covered(window, spans, [:pace, :flood])
    all = covered(window, spans, [:pace, :flood, :request])
    total = to - from
    %{total: total, pace: pace, flood: waits - pace, request: all - waits, rest: total - all}
  end

  # The length of the union of the spans of `kinds`, inside the window.
  defp covered({from, _to} = window, spans, kinds) do
    {length, _end} =
      spans
      |> Enum.filter(fn {kind, _start, _stop} -> kind in kinds end)
      |> Enum.flat_map(&clip(&1, window))
      |> Enum.sort()
      |> Enum.reduce({0, from}, &add/2)

    length
  end

  defp clip({_kind, start, stop}, {from, to}) when start < to and stop > from,
    do: [{max(start, from), min(stop, to)}]

  defp clip(_span, _window), do: []

  # `reached` is where what's counted so far ends.
  defp add({_start, stop}, {length, reached}) when stop <= reached, do: {length, reached}
  defp add({start, stop}, {length, reached}), do: {length + stop - max(start, reached), stop}

  defp count(modules, spans, kind, noun) do
    count =
      Enum.count(spans, fn {of, start, _stop} ->
        of == kind and Enum.any?(modules, fn {from, to} -> start >= from and start <= to end)
      end)

    "  (#{count} #{plural(count, noun)})"
  end

  defp slowest(entries, spans) do
    entries
    |> Enum.sort_by(fn {_kind, _label, from, to} -> from - to end)
    |> Enum.take(@slowest)
    |> Enum.map(fn {_kind, label, from, to} ->
      parts = parts({from, to}, spans)
      time = column(parts.total)
      "#{time}  (#{seconds(parts.pace)} + #{seconds(parts.flood)})  #{label}"
    end)
  end

  defp row(name, time, total, suffix) do
    percent = String.pad_leading("#{round(100 * time / max(total, 1))}%", 5)
    "  #{String.pad_trailing(name, 21)}#{column(time)}#{percent}#{suffix}"
  end

  defp sum(parts, key), do: Enum.sum_by(parts, &Map.fetch!(&1, key))

  defp column(time) do
    time
    |> seconds()
    |> String.pad_leading(10)
  end

  defp seconds(time) do
    ms = System.convert_time_unit(time, :native, :millisecond)
    :erlang.float_to_binary(ms / 1_000, decimals: 1) <> " s"
  end

  defp plural(1, noun), do: noun
  defp plural(_count, noun), do: noun <> "s"
end
