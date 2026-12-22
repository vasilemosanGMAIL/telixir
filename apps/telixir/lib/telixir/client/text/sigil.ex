defmodule Telixir.Client.Text.Sigil do
  @moduledoc """
  Compile-time side of `Telixir.Text`'s `~m` and `~h`: joins the sigil's literal parts with a
  placeholder for each interpolation, parses the markup once, and returns the code that
  renders it with the interpolated values (inserted as text, never parsed).

  Elixir's escapes (`\\n`, `\\t`, `\\u{...}`, ...) work as in strings. In `~m`, a backslash
  before punctuation stays for Markdown, so `~m"\\*"` is a literal `*`.
  """

  alias Telixir.Client.Text.Html
  alias Telixir.Client.Text.Markdown
  alias Telixir.Client.Text.Tree

  @doc "The code for a `~m` (`:markdown`) or `~h` (`:html`) sigil with `pieces`."
  @spec expand([Macro.t()], :markdown | :html, Macro.Env.t()) :: Macro.t()
  def expand(pieces, syntax, caller) do
    {source, values} = join(pieces, syntax, caller)
    parser = if syntax == :markdown, do: Markdown, else: Html

    case parser.parse(source, :erlang.list_to_tuple(values)) do
      {:ok, tree} -> Tree.quoted(tree)
      {:error, message} -> fail(caller, syntax, message)
    end
  end

  defp join(pieces, syntax, caller) do
    {parts, values} =
      Enum.reduce(pieces, {[], []}, fn
        piece, {parts, values} when is_binary(piece) ->
          {[parts, literal(piece, syntax, caller)], values}

        interpolation, {parts, values} ->
          {[parts, <<0, length(values)::16>>], [expression(interpolation) | values]}
      end)

    {:erlang.iolist_to_binary(parts), Enum.reverse(values)}
  end

  # `#{x}` arrives as `Kernel.to_string(x) :: binary`: the value is kept as it is, so a
  # Telixir.Text keeps its entities.
  defp expression({:"::", _meta, [{{:., _dot, [Kernel, :to_string]}, _call, [value]}, _type]}),
    do: value

  defp literal(piece, syntax, caller) do
    text = Macro.unescape_string(piece, &unescape(&1, syntax))

    if :binary.match(text, <<0>>) != :nomatch,
      do: fail(caller, syntax, "NUL characters aren't allowed"),
      else: text
  end

  defp unescape(char, :markdown)
       when char in ?!..?/ or char in ?:..?@ or char in ?[..?` or char in ?{..?~,
       do: false

  defp unescape(?0, _syntax), do: 0
  defp unescape(?n, _syntax), do: ?\n
  defp unescape(?t, _syntax), do: ?\t
  defp unescape(?r, _syntax), do: ?\r
  defp unescape(?s, _syntax), do: ?\s
  defp unescape(?e, _syntax), do: ?\e
  defp unescape(?a, _syntax), do: ?\a
  defp unescape(?b, _syntax), do: ?\b
  defp unescape(?f, _syntax), do: ?\f
  defp unescape(?v, _syntax), do: ?\v
  defp unescape(?d, _syntax), do: ?\d
  defp unescape(char, _syntax) when char in [?u, ?x], do: true
  defp unescape(char, _syntax), do: char

  @spec fail(Macro.Env.t(), :markdown | :html, String.t()) :: no_return()
  defp fail(caller, syntax, message) do
    sigil = if syntax == :markdown, do: "~m", else: "~h"
    raise CompileError, file: caller.file, line: caller.line, description: "#{sigil}: #{message}"
  end
end
