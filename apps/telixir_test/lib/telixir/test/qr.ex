defmodule Telixir.Test.QR do
  @moduledoc """
  Draws a QR code for a terminal, with EQRCode (an optional dependency of `telixir_test`: pure
  Elixir; add `{:eqrcode, "~> 0.3.0"}` to your project to log in by QR code).

  Two module rows per line with `▀`, in explicit black and white (so dark terminal themes
  don't invert it), inside the 4-module quiet zone scanners need. Uses RGB colours rather
  than the terminal's theme palette, whose foreground and background whites may differ.
  """

  @compile {:no_warn_undefined, EQRCode}
  @quiet 4

  @doc "Whether QR codes can be drawn: EQRCode is there."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(EQRCode)

  @doc "`url` as a QR code, as lines of terminal text with colour codes."
  @spec lines(String.t()) :: [String.t()]
  def lines(url) do
    %{matrix: matrix} = EQRCode.encode(url)
    {rows, blank} = frame(matrix)
    pairs = Enum.chunk_every(rows, 2, 2, [blank])
    Enum.map(pairs, fn [top, bottom] -> line(top, bottom) end)
  end

  # The module rows inside the quiet zone, and a blank row (to even out the last pair).
  defp frame(matrix) do
    rows = for row <- Tuple.to_list(matrix), do: pad(Tuple.to_list(row))
    [first | _rest] = rows
    blank = List.duplicate(0, length(first))
    margin = List.duplicate(blank, @quiet)
    {margin ++ rows ++ margin, blank}
  end

  defp pad(row), do: List.duplicate(0, @quiet) ++ row ++ List.duplicate(0, @quiet)

  # Foreground = top module, background = bottom module; reset at the end of the line.
  defp line(top, bottom) do
    cells = Enum.zip_with(top, bottom, &cell/2)
    IO.iodata_to_binary([cells, "\e[0m"])
  end

  defp cell(top, bottom),
    do: ["\e[38;2;", color(top), ";48;2;", color(bottom), "m▀"]

  defp color(1), do: "0;0;0"
  defp color(_module), do: "255;255;255"
end
