defmodule Telixir.Client.Text.Unparse do
  @moduledoc """
  Writes text and its entities as Markdown or HTML (`Telixir.Text.to_markdown/1`, `to_html/1`), so
  that parsing the result gives the same text and entities back.

  The text is cut at every entity boundary; at each cut, the entities ending there close and
  those starting there open (the longer first). Entities that overlap without nesting (other
  apps can send those) are closed and reopened around each other. Only formatting is written:
  what Telegram detects by itself (mentions, URLs, hashtags, ...) stays plain text.

  Markdown can't express everything: a quote that doesn't cover whole lines, a quote inside a
  quote, a link inside a link and an expandable quote are written without that entity (an
  expandable quote as a plain one), and a code block without a language that isn't one word.
  HTML expresses all of them.
  """

  alias Telixir.Client.Text.Markdown
  alias Telixir.Client.Text.UTF16

  @formatting [
    :bold,
    :italic,
    :underline,
    :strike,
    :spoiler,
    :code,
    :pre,
    :text_link,
    :text_mention,
    :custom_emoji,
    :blockquote
  ]
  @links [:text_link, :text_mention, :custom_emoji]
  @markers ~c"*_-~|"

  @doc "`text` with `entities` as Markdown (see `Telixir.Client.Text.Markdown`)."
  @spec markdown(String.t(), [Telixir.Entity.t()]) :: String.t()
  def markdown(text, entities), do: unparse(text, entities, :markdown)

  @doc "`text` with `entities` as HTML (see `Telixir.Client.Text.Html`)."
  @spec html(String.t(), [Telixir.Entity.t()]) :: String.t()
  def html(text, entities), do: unparse(text, entities, :html)

  defp unparse(text, entities, syntax) do
    length = UTF16.length(text)
    usable = usable(entities, text, length, syntax)
    initial = %{stack: [], pending: usable, out: [], syntax: syntax}
    pieces = pieces(text, positions(usable, length))
    final = Enum.reduce(pieces, initial, &piece/2)
    IO.iodata_to_binary(final.out)
  end

  # --- which entities --------------------------------------------------------------------------

  defp usable(entities, text, length, syntax) do
    entities
    |> Enum.flat_map(&clamp(&1, length))
    |> Enum.sort_by(&order/1)
    |> drop_inside_code()
    |> for_syntax(text, syntax)
  end

  # Formatting only, not empty, and within the text.
  defp clamp(%{type: type, offset: offset, length: units} = entity, length)
       when type in @formatting and units > 0 and offset < length,
       do: [%{entity | length: min(units, length - offset)}]

  defp clamp(_entity, _length), do: []

  defp order(entity), do: {entity.offset, -entity.length, rank(entity.type)}

  # Over the same text, a quote is outermost and code innermost (nothing can be inside it).
  defp rank(:blockquote), do: 0
  defp rank(type) when type in [:code, :pre], do: 2
  defp rank(_type), do: 1

  # Telegram allows nothing inside code: what's strictly inside it is left out. What covers
  # the same text is around it.
  defp drop_inside_code(entities) do
    code = for %{type: type} = entity <- entities, type in [:code, :pre], do: entity

    Enum.reject(entities, fn entity ->
      Enum.any?(code, &(inside?(entity, &1) and entity.length < &1.length))
    end)
  end

  defp for_syntax(entities, _text, :html), do: entities

  defp for_syntax(entities, text, :markdown) do
    entities
    |> Enum.filter(&(&1.type != :blockquote or whole_lines?(&1, text)))
    |> drop_nested(:blockquote)
    |> drop_nested(:links)
  end

  defp whole_lines?(%{offset: offset, length: length}, text) do
    before = if offset == 0, do: "\n", else: UTF16.slice(text, offset - 1, 1)
    after_end = UTF16.slice(text, offset + length, 1)
    before == "\n" and after_end in ["\n", ""]
  end

  # Keeps the outermost of a group (quotes, links) where they nest; entities come sorted, so
  # an outer one comes first.
  defp drop_nested(entities, group) do
    {kept, _outer} =
      Enum.reduce(entities, {[], []}, fn entity, {kept, outer} ->
        cond do
          not in_group?(entity, group) -> {[entity | kept], outer}
          Enum.any?(outer, &inside?(entity, &1)) -> {kept, outer}
          true -> {[entity | kept], [entity | outer]}
        end
      end)

    Enum.reverse(kept)
  end

  defp in_group?(%{type: type}, :links), do: type in @links
  defp in_group?(%{type: type}, kind), do: type == kind

  defp inside?(entity, entity), do: false

  defp inside?(entity, outer),
    do: entity.offset >= outer.offset and finish(entity) <= finish(outer)

  defp finish(entity), do: entity.offset + entity.length

  # --- cutting the text ------------------------------------------------------------------------

  defp positions(entities, length) do
    cuts = Enum.flat_map(entities, &[&1.offset, finish(&1)])
    unique = Enum.uniq([0, length | cuts])
    Enum.sort(unique)
  end

  # [{position, text from there to the next position}], the last one empty at the end.
  defp pieces(text, [position]), do: [{position, text}]

  defp pieces(text, [position, next | rest]) do
    size = UTF16.bytes(text, next - position)
    piece = binary_part(text, 0, size)
    [{position, piece} | pieces(binary_part(text, size, byte_size(text) - size), [next | rest])]
  end

  defp piece({position, text}, state) do
    closed = close_at(state, position)
    opened = open_at(closed, position)
    %{opened | out: [opened.out, escape(text, opened)]}
  end

  defp close_at(state, position) do
    if Enum.any?(state.stack, &(finish(&1) == position)),
      do: pop(state, position, []),
      else: state
  end

  # Closes the entities ending at `position`; others closed on the way (overlaps) reopen.
  defp pop(%{stack: [top | rest]} = state, position, reopen) do
    state = %{state | stack: rest, out: [state.out, close(top, state.syntax)]}
    reopen = if finish(top) == position, do: reopen, else: [top | reopen]

    if Enum.any?(rest, &(finish(&1) == position)),
      do: pop(state, position, reopen),
      else: Enum.reduce(reopen, state, &push/2)
  end

  defp open_at(%{pending: [%{offset: position} = entity | rest]} = state, position),
    do: open_at(push(entity, %{state | pending: rest}), position)

  defp open_at(state, _position), do: state

  defp push(entity, state),
    do: %{state | stack: [entity | state.stack], out: [state.out, open(entity, state.syntax)]}

  # --- Markdown --------------------------------------------------------------------------------

  defp open(%{type: :pre, language: language}, :markdown) do
    # Another user's message can name any language: one that Markdown wouldn't read back as
    # one (with a newline, say) would end the block and write formatting of its own.
    named = if language && Markdown.language?(language), do: language, else: ""
    ["```", named, "\n"]
  end

  defp open(%{type: type}, :markdown) when type in @links, do: "["
  defp open(%{type: :blockquote}, :markdown), do: "> "
  defp open(%{type: type}, :markdown), do: marker(type)

  defp open(%{type: type} = entity, :html), do: ["<", tag(type), attributes(entity), ">"]

  defp close(%{type: :pre}, :markdown), do: "\n```"
  defp close(%{type: :text_link, url: url}, :markdown), do: ["](", escape_url(url), ")"]
  defp close(%{type: :text_mention, user_id: id}, :markdown), do: "](tg://user?id=#{id})"
  defp close(%{type: :custom_emoji, custom_emoji_id: id}, :markdown), do: "](tg://emoji?id=#{id})"
  defp close(%{type: :blockquote}, :markdown), do: ""
  defp close(%{type: type}, :markdown), do: marker(type)

  defp close(%{type: :pre, language: language}, :html) when language not in [nil, ""],
    do: "</code></pre>"

  defp close(%{type: type}, :html), do: ["</", tag(type), ">"]

  defp marker(:bold), do: "**"
  defp marker(:italic), do: "__"
  defp marker(:underline), do: "--"
  defp marker(:strike), do: "~~"
  defp marker(:spoiler), do: "||"
  defp marker(:code), do: "`"

  defp escape(text, %{syntax: :html}), do: escape_html(text)

  defp escape(text, %{syntax: :markdown, stack: stack}) do
    cond do
      Enum.any?(stack, &(&1.type in [:code, :pre])) -> escape_code(text)
      Enum.any?(stack, &(&1.type == :blockquote)) -> quote_lines(escape_markdown(text))
      true -> escape_markdown(text)
    end
  end

  defp quote_lines(text), do: String.replace(text, "\n", "\n> ")

  @doc """
  Escapes `text` so Markdown reads it as plain text: `\\`, `` ` ``, `[` and `]` always, `>` at
  the start of a line, and `*`, `_`, `-`, `~` and `|` where they touch the same character or
  either end (where a marker could follow).

  ## Examples

      iex> Telixir.Client.Text.Unparse.escape_markdown("snake_case **not bold** a-b")
      "snake_case \\\\*\\\\*not bold\\\\*\\\\* a-b"

  """
  @spec escape_markdown(String.t()) :: String.t()
  def escape_markdown(text) do
    escaped = escape_md(text, 0, 0, nil, [])
    IO.iodata_to_binary(escaped)
  end

  # One pass: runs of plain bytes are copied whole (binary_part), only what needs a
  # backslash is built.
  defp escape_md(text, at, start, _previous, acc) when at == byte_size(text),
    do: [acc, binary_part(text, start, at - start)]

  defp escape_md(text, at, start, previous, acc) do
    char = :binary.at(text, at)
    next = if at + 1 < byte_size(text), do: :binary.at(text, at + 1)

    if escape?(char, previous, next) do
      plain = binary_part(text, start, at - start)
      escape_md(text, at + 1, at + 1, char, [acc, plain, <<?\\, char>>])
    else
      escape_md(text, at + 1, start, char, acc)
    end
  end

  defp escape?(char, _previous, _next) when char in ~c"\\`[]", do: true

  defp escape?(char, previous, next) when char in @markers,
    do: previous in [nil, char] or next in [nil, char]

  defp escape?(?>, previous, _next), do: previous in [nil, ?\n]
  defp escape?(_char, _previous, _next), do: false

  defp escape_code(text), do: String.replace(text, ["\\", "`"], &"\\#{&1}")
  defp escape_url(url), do: String.replace(url, ["\\", ")"], &"\\#{&1}")

  # --- HTML ------------------------------------------------------------------------------------

  defp tag(:bold), do: "b"
  defp tag(:italic), do: "i"
  defp tag(:underline), do: "u"
  defp tag(:strike), do: "s"
  defp tag(:spoiler), do: "tg-spoiler"
  defp tag(:code), do: "code"
  defp tag(:pre), do: "pre"
  defp tag(:blockquote), do: "blockquote"
  defp tag(:custom_emoji), do: "tg-emoji"
  defp tag(_link), do: "a"

  defp attributes(%{type: :pre, language: language}) when language not in [nil, ""],
    do: [~s(><code class="language-), escape_html(language), ~s(")]

  defp attributes(%{type: :text_link, url: url}), do: [~s( href="), escape_html(url), ~s(")]
  defp attributes(%{type: :text_mention, user_id: id}), do: ~s( href="tg://user?id=#{id}")
  defp attributes(%{type: :custom_emoji, custom_emoji_id: id}), do: ~s( emoji-id="#{id}")
  defp attributes(%{type: :blockquote, expandable?: true}), do: " expandable"
  defp attributes(_entity), do: []

  @doc """
  Escapes `text` for HTML: `&`, `<`, `>` and `"`.

  ## Examples

      iex> Telixir.Client.Text.Unparse.escape_html(~s(Jan <jan@example.com> & "co"))
      "Jan &lt;jan@example.com&gt; &amp; &quot;co&quot;"

  """
  @spec escape_html(String.t()) :: String.t()
  def escape_html(text) do
    escaped = escape_html(text, 0, 0, [])
    IO.iodata_to_binary(escaped)
  end

  defp escape_html(text, at, start, acc) when at == byte_size(text),
    do: [acc, binary_part(text, start, at - start)]

  defp escape_html(text, at, start, acc) do
    case html_entity(:binary.at(text, at)) do
      nil ->
        escape_html(text, at + 1, start, acc)

      entity ->
        plain = binary_part(text, start, at - start)
        escape_html(text, at + 1, at + 1, [acc, plain, entity])
    end
  end

  defp html_entity(?&), do: "&amp;"
  defp html_entity(?<), do: "&lt;"
  defp html_entity(?>), do: "&gt;"
  defp html_entity(?"), do: "&quot;"
  defp html_entity(_char), do: nil
end
