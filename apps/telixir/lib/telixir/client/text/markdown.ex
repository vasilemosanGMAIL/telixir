defmodule Telixir.Client.Text.Markdown do
  @moduledoc """
  Parses Markdown into a `Telixir.Client.Text.Tree`, for `Telixir.Text.markdown/1` and `~m`.

  The syntax is the one mtcute and Pyrogram share:

  | Markup | Entity |
  |---|---|
  | `**bold**` | `:bold` |
  | `__italic__` | `:italic` |
  | `--underline--` | `:underline` |
  | `~~strike~~` | `:strike` |
  | `\\|\\|spoiler\\|\\|` | `:spoiler` |
  | `` `code` `` | `:code` |
  | ```` ```lang ```` ... ```` ``` ```` | `:pre`, with the language on the first line |
  | `[text](url)` | `:text_link`; `tg://user?id=1` makes a `:text_mention`, `tg://emoji?id=1` a `:custom_emoji` |
  | `> ` at the start of lines | `:blockquote` |

  It's strict where a mistake would change the message: a marker left open, markers closed in
  the wrong order, an unclosed code block or link URL are errors, never silently dropped. It's
  lenient where text is usually meant: a single `*`, `_`, `-`, `~` or `|` is text, so is a run
  of three or more (`---`, `___`), and a `[` without a `](url)` after its `]` is text too.

  A backslash escapes any ASCII punctuation (`\\*\\*` is `**`). In code and code blocks only
  `` \\` `` and `\\\\` are escapes; everything else is literal.

  Values (`{:value, _}` nodes, from a sigil's interpolations) come in the input as a 0 byte
  and a 16-bit index into `values`; they're never parsed.
  """

  import Bitwise

  alias Telixir.Client.Text.Stack

  @markers %{?* => :bold, ?_ => :italic, ?- => :underline, ?~ => :strike, ?| => :spoiler}
  @marker_chars Map.keys(@markers)
  # Bytes that end a run of plain text, as bit masks (bit n set: byte n stops).
  @stops Enum.reduce([0 | ~c"\\*_-~|`[]\n"], 0, &(&2 ||| 1 <<< &1))
  @url_stops Enum.reduce([?), ?\\, 0], 0, &(&2 ||| 1 <<< &1))
  @code_stops Enum.reduce([?`, ?\\, 0], 0, &(&2 ||| 1 <<< &1))
  @names %{
    bold: "**",
    italic: "__",
    underline: "--",
    strike: "~~",
    spoiler: "||",
    text_link: "[",
    blockquote: ">",
    code: "`",
    pre: "```"
  }

  defguardp punctuation?(char)
            when char in ?!..?/ or char in ?:..?@ or char in ?[..?` or char in ?{..?~

  defguardp value?(state, index) when index < tuple_size(state.values)

  @doc """
  Parses `markdown`, where each `<<0, index::16>>` stands for `elem(values, index)`.

  ## Examples

      iex> Telixir.Client.Text.Markdown.parse("**Hi** you", {})
      {:ok, [{:bold, %{}, [{:text, "Hi"}]}, {:text, " you"}]}

  """
  @spec parse(binary(), tuple()) :: {:ok, Telixir.Client.Text.Tree.tree()} | {:error, String.t()}
  def parse(markdown, values) do
    state = %{stack: Stack.new(), mode: :normal, line?: true, values: values}

    with {:ok, state} <- normal(markdown, state) do
      finish(state)
    end
  end

  # --- text ----------------------------------------------------------------------------------

  defp normal(<<>>, state), do: {:ok, state}
  defp normal(">" <> rest, %{line?: true} = state), do: quote_line(rest, state)

  defp normal(<<0, index::16, rest::binary>>, state) when value?(state, index),
    do: normal(rest, value(state, index))

  defp normal(<<?\\, char, rest::binary>>, state) when punctuation?(char),
    do: normal(rest, text(state, <<char>>))

  defp normal("```" <> rest, state), do: open_pre(rest, state)
  defp normal("`" <> rest, state), do: code(rest, open(state, :code, :code))

  # Three or more in a row (`---`, `___`) are text, except `****` right after an opening
  # `**`: two entities side by side, the first closing and the next opening.
  defp normal(<<char, char2, char3, _rest::binary>> = all, state)
       when char in @marker_chars and char2 == char and char3 == char do
    count = run_length(all, char, 0)
    kind = Map.fetch!(@markers, char)
    rest = binary_part(all, count, byte_size(all) - count)

    if count == 4 and Stack.top(state.stack) == kind,
      do: normal(rest, open(close(state), kind, :normal)),
      else: normal(rest, text(state, binary_part(all, 0, count)))
  end

  defp normal(<<char, char2, rest::binary>>, state)
       when char in @marker_chars and char2 == char,
       do: toggle(Map.fetch!(@markers, char), rest, state)

  defp normal("[" <> rest, state), do: normal(rest, open(state, :text_link, :normal))
  defp normal("]" <> rest, state), do: bracket(rest, state)
  defp normal("\n" <> rest, state), do: newline(rest, state)

  defp normal(<<_char, rest::binary>> = all, state) do
    length = plain(rest, @stops, 1)
    rest = binary_part(all, length, byte_size(all) - length)
    normal(rest, text(state, binary_part(all, 0, length)))
  end

  defp run_length(<<char, rest::binary>>, char, n), do: run_length(rest, char, n + 1)
  defp run_length(_rest, _char, n), do: n

  defp plain(<<char, _rest::binary>>, stops, n) when (stops >>> char &&& 1) == 1, do: n
  defp plain(<<_char, rest::binary>>, stops, n), do: plain(rest, stops, n + 1)
  defp plain(<<>>, _stops, n), do: n

  # --- **bold** and friends ------------------------------------------------------------------

  defp toggle(kind, rest, state) do
    top = Stack.top(state.stack)

    cond do
      top == kind ->
        normal(rest, close(state))

      top == :text_link and Stack.open?(state.stack, kind) ->
        toggle(kind, rest, unwrap_link(state))

      Stack.open?(state.stack, kind) ->
        {:error, order(top, kind)}

      true ->
        normal(rest, open(state, kind, :normal))
    end
  end

  defp order(inner, outer),
    do: "#{@names[inner]} must be closed before #{@names[outer]}"

  # --- [links](url) --------------------------------------------------------------------------

  defp bracket("(" <> rest, %{stack: [{:text_link, _attrs, _children} | _outer]} = state) do
    stack = Stack.put_attrs(state.stack, %{url: []})
    url(rest, %{state | stack: stack, mode: :url})
  end

  defp bracket(rest, %{stack: [{:text_link, _attrs, _children} | _outer]} = state),
    do: normal(rest, %{state | stack: Stack.unwrap(state.stack, "[", "]")})

  defp bracket(rest, state), do: normal(rest, text(state, "]"))

  defp url(<<>>, state), do: {:ok, state}

  defp url(<<0, index::16, rest::binary>>, state) when value?(state, index),
    do: url(rest, url_part(state, {:value, elem(state.values, index)}))

  defp url(<<?\\, char, rest::binary>>, state) when char in [?), ?\\],
    do: url(rest, url_part(state, {:text, <<char>>}))

  defp url(")" <> rest, state) do
    %{url: parts} = Stack.attrs(state.stack)
    stack = Stack.put_attrs(state.stack, %{url: Enum.reverse(parts)})
    normal(rest, %{state | stack: Stack.close(stack), mode: :normal, line?: false})
  end

  defp url(<<_char, rest::binary>> = all, state) do
    length = plain(rest, @url_stops, 1)
    rest = binary_part(all, length, byte_size(all) - length)
    url(rest, url_part(state, {:text, binary_part(all, 0, length)}))
  end

  defp url_part(state, part) do
    %{url: parts} = Stack.attrs(state.stack)
    %{state | stack: Stack.put_attrs(state.stack, %{url: [part | parts]})}
  end

  defp unwrap_link(state), do: %{state | stack: Stack.unwrap(state.stack, "[", "")}

  # --- `code` and ```blocks``` ---------------------------------------------------------------

  defp open_pre(rest, state) do
    {language, rest} = language(rest)
    pre(rest, open(state, :pre, :pre, %{language: language}))
  end

  defp language(rest) do
    case :binary.split(rest, "\n") do
      [first, after_newline] -> if language?(first), do: {first, after_newline}, else: {"", rest}
      [_one_line] -> {"", rest}
    end
  end

  @doc """
  Whether `text` can be the language of a code block: what follows the opening fence on its
  line, up to 64 bytes without spaces. Anything else there is part of the code.

  ## Examples

      iex> Telixir.Client.Text.Markdown.language?("c++")
      true

      iex> Telixir.Client.Text.Markdown.language?("a\\nb")
      false

  """
  @spec language?(String.t()) :: boolean()
  def language?(text),
    do: byte_size(text) <= 64 and String.match?(text, ~r/\A[\w+#.\-]*\z/u)

  defp code(rest, state), do: literal(rest, state, "`")
  defp pre(rest, state), do: literal(rest, state, "```")

  defp literal(<<>>, state, _fence), do: {:ok, state}

  defp literal(<<0, index::16, rest::binary>>, state, fence) when value?(state, index),
    do: literal(rest, value(state, index), fence)

  defp literal(<<?\\, char, rest::binary>>, state, fence) when char in [?`, ?\\],
    do: literal(rest, text(state, <<char>>), fence)

  defp literal(rest, state, fence) do
    if String.starts_with?(rest, fence) do
      tail = binary_part(rest, byte_size(fence), byte_size(rest) - byte_size(fence))
      stack = if fence == "```", do: Stack.trim_newline(state.stack), else: state.stack
      normal(tail, %{state | stack: Stack.close(stack), mode: :normal, line?: false})
    else
      <<_char, after_first::binary>> = rest
      length = plain(after_first, @code_stops, 1)
      tail = binary_part(rest, length, byte_size(rest) - length)
      literal(tail, text(state, binary_part(rest, 0, length)), fence)
    end
  end

  # --- > quotes ------------------------------------------------------------------------------

  defp quote_line(rest, state) do
    state = unwrap_links(state)

    case Stack.top(state.stack) do
      :root ->
        rest = skip_space(rest)
        normal(rest, open(state, :blockquote, :normal, %{expandable?: false}))

      inner ->
        {:error, "a quote can't start inside #{@names[inner]}"}
    end
  end

  defp newline(rest, state) do
    cond do
      not Stack.open?(state.stack, :blockquote) ->
        normal(rest, %{text(state, "\n") | line?: true})

      String.starts_with?(rest, ">") ->
        normal(skip_space(binary_part(rest, 1, byte_size(rest) - 1)), text(state, "\n"))

      true ->
        with {:ok, state} <- close_quote(unwrap_links(state)) do
          normal(rest, %{text(state, "\n") | line?: true})
        end
    end
  end

  defp close_quote(state) do
    case Stack.top(state.stack) do
      :blockquote -> {:ok, close(state)}
      inner -> {:error, "#{@names[inner]} must be closed before the quote ends"}
    end
  end

  defp skip_space(" " <> rest), do: rest
  defp skip_space(rest), do: rest

  defp unwrap_links(%{stack: [{:text_link, _attrs, _children} | _outer]} = state),
    do: unwrap_links(unwrap_link(state))

  defp unwrap_links(state), do: state

  # --- the end -------------------------------------------------------------------------------

  defp finish(%{mode: :code}), do: {:error, "unclosed `"}
  defp finish(%{mode: :pre}), do: {:error, "unclosed ```"}
  defp finish(%{mode: :url}), do: {:error, "unclosed link: missing )"}

  defp finish(state) do
    case Stack.top(state.stack) do
      :root -> {:ok, Stack.tree(state.stack)}
      :text_link -> finish(unwrap_link(state))
      :blockquote -> finish(close(state))
      inner -> {:error, "unclosed #{@names[inner]}"}
    end
  end

  # --- helpers -------------------------------------------------------------------------------

  defp text(state, text),
    do: %{state | stack: Stack.emit(state.stack, {:text, text}), line?: false}

  defp value(state, index) do
    node = {:value, elem(state.values, index)}
    %{state | stack: Stack.emit(state.stack, node), line?: false}
  end

  defp open(state, kind, mode, attrs \\ %{}),
    do: %{state | stack: Stack.open(state.stack, kind, attrs), mode: mode, line?: false}

  defp close(state), do: %{state | stack: Stack.close(state.stack), line?: false}
end
