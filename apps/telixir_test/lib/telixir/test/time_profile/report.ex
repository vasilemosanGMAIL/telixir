defmodule Telixir.Test.TimeProfile.Report do
  @moduledoc false

  # Works on intervals, in native time units. A moment that's in several kinds of span (a client
  # asks for updates while a test waits for its turn) counts for the first of them: pacing,
  # FLOOD_WAIT (which is inside its request's span), requests.

  @slowest 10

  @type window :: {from :: integer(), to :: integer()}
  @type entry :: {:setup | :test, label :: String.t(), from :: integer(), to :: integer()}
  @type span :: {:pace | :flood | :request, from :: integer(), to :: integer()}

  # A kind has one color in the whole report. Only ANSI's named colors: they follow the
  # terminal's theme. Nothing is said by color alone.
  @colors %{pace: :yellow, flood: :red, request: :cyan, rest: :green}

  @rows [
    {:pace, "pacing", "send"},
    {:flood, "FLOOD_WAIT", "wait"},
    {:request, "requests to Telegram", "request"},
    {:rest, "the bot and the tests", nil}
  ]

  @doc """
  The report of the live modules' windows, their tests and setups, and the spans seen; with
  ANSI colors when `color?`.
  """
  @spec text([window(), ...], [entry()], [span()], boolean()) :: String.t()
  def text(modules, entries, spans, color?) do
    parts = Enum.map(modules, &parts(&1, spans))
    count = Enum.count(entries, &(elem(&1, 0) == :test))
    total = sum(parts, :total)
    title = "Time profile of #{count} live #{plural(count, "test")}: #{seconds(total)}"

    lines =
      [["\n", paint(title, :bright, color?)]] ++
        rows(parts, total, {modules, spans}, color?) ++ slowest(entries, spans, color?)

    lines
    |> Enum.intersperse("\n")
    |> IO.iodata_to_binary()
  end

  defp rows(parts, total, {modules, spans}, color?) do
    for {kind, name, noun} <- @rows do
      time = sum(parts, kind)
      text = row(name, time, total)
      [paint(text, style(kind, time), color?), count(modules, spans, kind, noun, color?)]
    end
  end

  # What took no time doesn't stand out.
  defp style(_kind, 0), do: :faint
  defp style(kind, _time), do: Map.fetch!(@colors, kind)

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

  defp count(_modules, _spans, _kind, nil, _color?), do: []

  defp count(modules, spans, kind, noun, color?) do
    count =
      Enum.count(spans, fn {of, start, _stop} ->
        of == kind and Enum.any?(modules, fn {from, to} -> start >= from and start <= to end)
      end)

    paint("  (#{count} #{plural(count, noun)})", :faint, color?)
  end

  # The header's colors are the legend of the two times.
  defp slowest(entries, spans, color?) do
    pacing = paint("pacing", @colors.pace, color?)
    flood = paint("FLOOD_WAIT", @colors.flood, color?)

    slowest =
      entries
      |> Enum.sort_by(fn {_kind, _label, from, to} -> from - to end)
      |> Enum.take(@slowest)
      |> Enum.map(fn {_kind, label, from, to} -> {label, parts({from, to}, spans)} end)

    widths = %{pace: width(slowest, :pace), flood: width(slowest, :flood)}
    lines = Enum.map(slowest, &entry(&1, widths, color?))
    [["\nThe slowest, with their ", pacing, " and ", flood, ":"] | lines]
  end

  # The longest time of a kind sets its column's width, so the labels line up.
  defp width(slowest, kind) do
    slowest
    |> Enum.map(fn {_label, parts} ->
      parts
      |> Map.fetch!(kind)
      |> seconds()
      |> String.length()
    end)
    |> Enum.max(fn -> 0 end)
  end

  defp entry({label, parts}, widths, color?) do
    time = column(parts.total)
    pace = part(parts, :pace, widths, color?)
    flood = part(parts, :flood, widths, color?)
    [paint(time, :bright, color?), "  (", pace, " + ", flood, ")  ", label]
  end

  defp part(parts, kind, widths, color?) do
    time = Map.fetch!(parts, kind)
    width = Map.fetch!(widths, kind)

    text =
      time
      |> seconds()
      |> String.pad_leading(width)

    paint(text, style(kind, time), color?)
  end

  defp row(name, time, total) do
    percent = String.pad_leading("#{round(100 * time / max(total, 1))}%", 5)
    "  #{String.pad_trailing(name, 21)}#{column(time)}#{percent}"
  end

  defp paint(text, _style, false), do: text
  defp paint(text, style, true), do: IO.ANSI.format([style, text], true)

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
