defmodule Telixir.Client.Text.Html do
  @moduledoc """
  Parses Telegram's HTML into a `Telixir.Client.Text.Tree`, for `Telixir.Text.html/1` and `~h`.

  Tags, as the Bot API defines them:

  | Tags | Entity |
  |---|---|
  | `<b>`, `<strong>` | `:bold` |
  | `<i>`, `<em>` | `:italic` |
  | `<u>`, `<ins>` | `:underline` |
  | `<s>`, `<strike>`, `<del>` | `:strike` |
  | `<tg-spoiler>`, `<span class="tg-spoiler">` | `:spoiler` |
  | `<code>` | `:code` |
  | `<pre>`, `<pre><code class="language-x">` | `:pre` |
  | `<a href="...">` | `:text_link`; `tg://user?id=1` makes a `:text_mention` |
  | `<tg-emoji emoji-id="...">` | `:custom_emoji` |
  | `<blockquote>`, `<blockquote expandable>` | `:blockquote` |
  | `<br>` | a newline |

  Whitespace and newlines are kept as written. `&lt;`, `&gt;`, `&amp;`, `&quot;`, `&apos;`,
  `&nbsp;` and numeric references (`&#128077;`, `&#x1F44D;`) are decoded; any other `&` is
  text, and so is a `<` that doesn't start a tag (`a < b`, `<3`).

  Strict where a mistake would change the message: an unknown tag, a tag left open or closed
  out of order, a tag inside `<code>` or `<pre>`, and a quote inside a quote are errors.
  Unknown attributes are ignored.

  Values come in the input as a 0 byte and a 16-bit index into `values`, as in
  `Telixir.Client.Text.Markdown`; they may stand for text or for part of an attribute's value.
  """

  import Bitwise

  alias Telixir.Client.Text.Stack

  # Bytes that end a run of plain text, as bit masks (bit n set: byte n stops).
  @text_stops Enum.reduce([?<, ?&, 0], 0, &(&2 ||| 1 <<< &1))
  @value_stops Enum.reduce([?&, 0], 0, &(&2 ||| 1 <<< &1))
  @unquoted_stops Enum.reduce([?\s, ?\t, ?\n, ?\r, ?>], 0, &(&2 ||| 1 <<< &1))

  @aliases %{
    "b" => :bold,
    "strong" => :bold,
    "i" => :italic,
    "em" => :italic,
    "u" => :underline,
    "ins" => :underline,
    "s" => :strike,
    "strike" => :strike,
    "del" => :strike,
    "tg-spoiler" => :spoiler,
    "code" => :code,
    "pre" => :pre,
    "a" => :text_link,
    "blockquote" => :blockquote,
    "tg-emoji" => :custom_emoji
  }

  @tags %{
    bold: "b",
    italic: "i",
    underline: "u",
    strike: "s",
    spoiler: "tg-spoiler",
    code: "code",
    pre: "pre",
    pre_code: "code",
    text_link: "a",
    blockquote: "blockquote",
    custom_emoji: "tg-emoji"
  }

  @named %{
    "lt" => "<",
    "gt" => ">",
    "amp" => "&",
    "quot" => "\"",
    "apos" => "'",
    "nbsp" => " "
  }

  defguardp value?(state, index) when index < tuple_size(state.values)
  defguardp name_start?(char) when char in ?a..?z or char in ?A..?Z or char == ?/

  @doc """
  Parses `html`, where each `<<0, index::16>>` stands for `elem(values, index)`.

  ## Examples

      iex> Telixir.Client.Text.Html.parse("<b>Hi</b> &amp; you", {})
      {:ok, [{:bold, %{}, [{:text, "Hi"}]}, {:text, " & you"}]}

  """
  @spec parse(binary(), tuple()) :: {:ok, Telixir.Client.Text.Tree.tree()} | {:error, String.t()}
  def parse(html, values) do
    with {:ok, state} <- text(html, %{stack: Stack.new(), values: values}) do
      case Stack.top(state.stack) do
        :root -> {:ok, Stack.tree(state.stack)}
        kind -> {:error, "unclosed <#{@tags[kind]}>"}
      end
    end
  end

  # --- text ----------------------------------------------------------------------------------

  defp text(<<>>, state), do: {:ok, state}

  defp text(<<0, index::16, rest::binary>>, state) when value?(state, index),
    do: text(rest, emit(state, {:value, elem(state.values, index)}))

  defp text(<<?<, char, _rest::binary>> = all, state) when name_start?(char),
    do: tag(binary_part(all, 1, byte_size(all) - 1), state)

  defp text("&" <> rest, state) do
    {decoded, rest} = reference(rest)
    text(rest, emit(state, {:text, decoded}))
  end

  defp text(<<_char, rest::binary>> = all, state) do
    length = plain(rest, @text_stops, 1)
    rest = binary_part(all, length, byte_size(all) - length)
    text(rest, emit(state, {:text, binary_part(all, 0, length)}))
  end

  defp plain(<<char, _rest::binary>>, stops, n) when (stops >>> char &&& 1) == 1, do: n
  defp plain(<<_char, rest::binary>>, stops, n), do: plain(rest, stops, n + 1)
  defp plain(<<>>, _stops, n), do: n

  # An entity reference after `&`: its text and what follows, or a plain `&`.
  defp reference(rest) do
    window = binary_part(rest, 0, min(byte_size(rest), 12))

    with [name, _after_name] <- :binary.split(window, ";"),
         {:ok, decoded} <- decode(name) do
      skip = byte_size(name) + 1
      {decoded, binary_part(rest, skip, byte_size(rest) - skip)}
    else
      _not_a_reference -> {"&", rest}
    end
  end

  defp decode("#x" <> hex), do: code_point(Integer.parse(hex, 16))
  defp decode("#X" <> hex), do: code_point(Integer.parse(hex, 16))
  defp decode("#" <> decimal), do: code_point(Integer.parse(decimal))
  defp decode(name), do: Map.fetch(@named, name)

  defp code_point({point, ""}) when point in 1..0xD7FF or point in 0xE000..0x10FFFF,
    do: {:ok, <<point::utf8>>}

  defp code_point(_other), do: :error

  # --- tags ----------------------------------------------------------------------------------

  defp tag("/" <> rest, state) do
    {name, rest} = name(rest)

    case skip_space(rest) do
      ">" <> rest -> with {:ok, state} <- close_tag(name, state), do: text(rest, state)
      _other -> {:error, "unclosed tag </#{name}"}
    end
  end

  defp tag(rest, state) do
    {name, rest} = name(rest)

    with {:ok, attrs, rest} <- attributes(rest, %{}, name) do
      with {:ok, state} <- open_tag(name, attrs, state), do: text(rest, state)
    end
  end

  defp name(rest) do
    length = name_length(rest, 0)
    name = binary_part(rest, 0, length)
    {String.downcase(name), binary_part(rest, length, byte_size(rest) - length)}
  end

  defp name_length(<<char, rest::binary>>, n)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?-, ?_, ?:],
       do: name_length(rest, n + 1)

  defp name_length(_rest, n), do: n

  defp skip_space(<<char, rest::binary>>) when char in [?\s, ?\t, ?\n, ?\r], do: skip_space(rest)
  defp skip_space(rest), do: rest

  defp attributes(rest, attrs, tag) do
    case skip_space(rest) do
      ">" <> rest ->
        {:ok, attrs, rest}

      "/>" <> rest ->
        {:ok, attrs, rest}

      <<char, _name::binary>> = rest when char in ?a..?z or char in ?A..?Z ->
        attribute(rest, attrs, tag)

      _other ->
        {:error, "unclosed tag <#{tag}"}
    end
  end

  defp attribute(rest, attrs, tag) do
    {name, rest} = name(rest)

    case skip_space(rest) do
      "=" <> rest ->
        with {:ok, value, rest} <- attribute_value(skip_space(rest), tag) do
          attributes(rest, Map.put(attrs, name, value), tag)
        end

      rest ->
        attributes(rest, Map.put(attrs, name, [{:text, ""}]), tag)
    end
  end

  defp attribute_value(<<quote, rest::binary>>, tag) when quote in [?", ?'] do
    case :binary.split(rest, <<quote>>) do
      [value, rest] -> {:ok, parts(value, []), rest}
      [_unclosed] -> {:error, "unclosed tag <#{tag}"}
    end
  end

  defp attribute_value(rest, tag) do
    length = plain(rest, @unquoted_stops, 0)

    if length == 0 do
      {:error, "unclosed tag <#{tag}"}
    else
      tail = binary_part(rest, length, byte_size(rest) - length)
      {:ok, parts(binary_part(rest, 0, length), []), tail}
    end
  end

  # An attribute value's parts: text (references decoded) and values.
  defp parts(<<>>, acc), do: Enum.reverse(acc)
  defp parts(<<0, index::16, rest::binary>>, acc), do: parts(rest, [{:value, index} | acc])

  defp parts("&" <> rest, acc) do
    {decoded, rest} = reference(rest)
    parts(rest, [{:text, decoded} | acc])
  end

  defp parts(<<_char, rest::binary>> = all, acc) do
    length = plain(rest, @value_stops, 1)
    rest = binary_part(all, length, byte_size(all) - length)
    parts(rest, [{:text, binary_part(all, 0, length)} | acc])
  end

  # --- opening and closing -------------------------------------------------------------------

  defp open_tag("br", _attrs, state), do: {:ok, emit(state, {:text, "\n"})}

  defp open_tag("code", attrs, %{stack: [{:pre, %{language: ""}, []} | _outer]} = state) do
    with {:ok, class} <- literal(state, attrs, "class") do
      language = String.replace_prefix(class || "", "language-", "")
      stack = Stack.put_attrs(state.stack, %{language: language})
      {:ok, %{state | stack: Stack.open(stack, :pre_code)}}
    end
  end

  defp open_tag(name, attrs, state) do
    top = Stack.top(state.stack)

    with {:ok, kind} <- kind(name, attrs, state),
         :ok <- nesting(top, kind, state.stack),
         {:ok, kind_attrs} <- kind_attrs(kind, attrs, state, name) do
      {:ok, %{state | stack: Stack.open(state.stack, kind, kind_attrs)}}
    end
  end

  defp kind("span", attrs, state) do
    case literal(state, attrs, "class") do
      {:ok, "tg-spoiler"} -> {:ok, :spoiler}
      _other -> {:error, ~s(<span> is only supported as <span class="tg-spoiler">)}
    end
  end

  defp kind(name, _attrs, _state) do
    case Map.fetch(@aliases, name) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, "unsupported tag <#{name}>"}
    end
  end

  defp nesting(top, _kind, _stack) when top in [:code, :pre, :pre_code],
    do: {:error, "nothing can go inside <#{@tags[top]}>"}

  defp nesting(_top, :blockquote, stack) do
    if Stack.open?(stack, :blockquote), do: {:error, "a quote can't go inside a quote"}, else: :ok
  end

  defp nesting(_top, _kind, _stack), do: :ok

  defp kind_attrs(:pre, attrs, state, _name) do
    with {:ok, language} <- literal(state, attrs, "language"),
         do: {:ok, %{language: language || ""}}
  end

  defp kind_attrs(:blockquote, attrs, _state, _name),
    do: {:ok, %{expandable?: Map.has_key?(attrs, "expandable")}}

  defp kind_attrs(:text_link, attrs, state, name), do: required(attrs, "href", :url, state, name)

  defp kind_attrs(:custom_emoji, attrs, state, name),
    do: required(attrs, "emoji-id", :id, state, name)

  defp kind_attrs(_kind, _attrs, _state, _name), do: {:ok, %{}}

  defp required(attrs, attribute, key, state, name) do
    case Map.fetch(attrs, attribute) do
      {:ok, parts} -> {:ok, %{key => Enum.map(parts, &with_value(&1, state))}}
      :error -> {:error, "<#{name}> needs #{attribute}"}
    end
  end

  defp with_value({:value, index}, state), do: {:value, elem(state.values, index)}
  defp with_value(text, _state), do: text

  # An attribute that must be written out (a class, a language), not interpolated.
  defp literal(_state, attrs, name) do
    case Map.get(attrs, name) do
      nil ->
        {:ok, nil}

      parts ->
        if Enum.all?(parts, &match?({:text, _}, &1)),
          do: {:ok, Enum.map_join(parts, &elem(&1, 1))},
          else: {:error, "#{name} must be written out, not interpolated"}
    end
  end

  defp close_tag(name, state) do
    top = Stack.top(state.stack)
    expected = Map.get(@tags, top)

    cond do
      top == :pre_code and name == "code" -> {:ok, %{state | stack: Stack.dissolve(state.stack)}}
      closes?(name, top) -> {:ok, %{state | stack: Stack.close(state.stack)}}
      top == :root -> {:error, "</#{name}> closes nothing"}
      true -> {:error, "</#{name}> found where </#{expected}> was expected"}
    end
  end

  defp closes?("span", :spoiler), do: true
  defp closes?(name, kind), do: Map.get(@aliases, name) == kind

  defp emit(state, node), do: %{state | stack: Stack.emit(state.stack, node)}
end
