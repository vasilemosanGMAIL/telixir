defmodule Telixir.Text do
  # The formatting API in one place: parsers, renderer, sigils and the way back to markup.
  # Its dependencies are that breadth, not coupling (like the Telixir facade).
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  Formatted text: a string and its `Telixir.Entity` list. Everything that sends text takes a
  `Telixir.Text` as well as a string; a plain string is always sent as plain text.

  ## Writing it

  With the `~m` (Markdown) and `~h` (HTML) sigils, after `import Telixir.Text, only: :sigils`:

      Telixir.send_message(:agent_42, lead, ~m"Hi **#{lead.name}**, the viewing is at #{time}")
      Telixir.send_message(:agent_42, lead, ~h"<b>Found</b> #{count} homes in #{city}")

    * The markup is parsed **at compile time**: a mistake (an unclosed `**`, an unknown tag)
      is a compile error, and sending costs nothing to parse.
    * Interpolated values are inserted **as text, never parsed**, so a name with `_`, `*`,
      `<` or `&` in it stays as written. An interpolated `Telixir.Text` keeps its formatting.

  With functions, for text built in code:

      Telixir.Text.concat(["Hi ", Telixir.Text.bold(name), ", see ", Telixir.Text.link("the listing", url)])

  From a string at run time (templates kept in a database, say), with `markdown/1`,
  `html/1`, or the `:parse_mode` option of `Telixir.send_message/4`. They return an error for bad
  markup instead of dropping it. Never pass text from users through them: use a sigil or the
  builders, or escape it first (`escape_markdown/1`, `escape_html/1`).

  Markdown: `**bold**`, `__italic__`, `--underline--`, `~~strike~~`, `||spoiler||`,
  `` `code` ``, ```` ```lang ```` blocks, `[text](url)` (with `tg://user?id=` for a mention),
  and `> ` quotes; `\` escapes punctuation. HTML: Telegram's tags (`<b>`, `<i>`, `<u>`, `<s>`,
  `<tg-spoiler>`, `<code>`, `<pre>`, `<a href>`, `<blockquote expandable>`, `<tg-emoji>`,
  `<br>`). Whitespace is kept as written in both. The details are in
  `Telixir.Client.Text.Markdown` and `Telixir.Client.Text.Html`.

  ## Reading it

  `to_markdown/1` and `to_html/1` turn a `Telixir.Message` (or a `Telixir.Text`) back into markup, with
  the text escaped; parsing the result gives the same message. `Telixir.Entity.text/2` gives the
  part of the text an entity covers.

  Offsets count UTF-16 code units, as Telegram does; these functions count them for you.
  """

  alias Telixir.Client.Text.Html
  alias Telixir.Client.Text.Markdown
  alias Telixir.Client.Text.Sigil
  alias Telixir.Client.Text.Tree
  alias Telixir.Client.Text.Unparse

  defstruct text: "", entities: []

  @type t :: %__MODULE__{text: String.t(), entities: [Telixir.Entity.t()]}

  @typedoc "Text to format: a string, a `Telixir.Text`, or a list of them (joined)."
  @type content :: String.t() | t() | [content()]

  @doc """
  `content` as a `Telixir.Text`: a list is joined, a string is plain text.

  ## Examples

      iex> Telixir.Text.new(["a", Telixir.Text.bold("b")])
      %Telixir.Text{text: "ab", entities: [%Telixir.Entity{type: :bold, offset: 1, length: 1}]}

  """
  @spec new(content()) :: t()
  def new(content), do: render([{:value, content}])

  @doc false
  # What the sigils' code calls at run time, with the interpolated values in place.
  @spec render(Tree.tree()) :: t()
  def render(tree) do
    {text, entities} = Tree.render(tree)
    %__MODULE__{text: text, entities: entities}
  end

  @doc "Joins `contents` into one `Telixir.Text`, shifting each part's entities."
  @spec concat([content()]) :: t()
  def concat(contents) when is_list(contents), do: new(contents)

  @doc "`content` in bold."
  @spec bold(content()) :: t()
  def bold(content), do: wrap(:bold, content)

  @doc "`content` in italics."
  @spec italic(content()) :: t()
  def italic(content), do: wrap(:italic, content)

  @doc "`content` underlined."
  @spec underline(content()) :: t()
  def underline(content), do: wrap(:underline, content)

  @doc "`content` struck through."
  @spec strike(content()) :: t()
  def strike(content), do: wrap(:strike, content)

  @doc "`content` hidden until tapped."
  @spec spoiler(content()) :: t()
  def spoiler(content), do: wrap(:spoiler, content)

  @doc "`content` as inline code (its own formatting is dropped: Telegram allows none)."
  @spec code(content()) :: t()
  def code(content), do: wrap(:code, content)

  @doc "`content` as a code block, in `language` (optional)."
  @spec pre(content(), String.t()) :: t()
  def pre(content, language \\ ""), do: wrap(:pre, content, %{language: language})

  @doc """
  `content` linking to `url`.

  ## Examples

      iex> Telixir.Text.link("listing", "https://example.com/h/12").entities
      [%Telixir.Entity{type: :text_link, offset: 0, length: 7, url: "https://example.com/h/12"}]

  """
  @spec link(content(), String.t()) :: t()
  def link(content, url) when is_binary(url),
    do: wrap(:text_link, content, %{url: [{:text, url}]})

  @doc """
  `content` linking to a user (a mention that works without a username). Sending it needs the
  user in the client's peer cache.
  """
  @spec mention(content(), Telixir.User.t() | pos_integer()) :: t()
  def mention(content, %Telixir.User{id: id}), do: mention(content, id)

  def mention(content, user_id) when is_integer(user_id) and user_id > 0,
    do: wrap(:text_link, content, %{url: [{:text, "tg://user?id=#{user_id}"}]})

  @doc "`content` as a quote; `expandable: true` shows it collapsed."
  @spec blockquote(content(), keyword()) :: t()
  def blockquote(content, opts \\ []),
    do: wrap(:blockquote, content, %{expandable?: opts[:expandable] == true})

  @doc "A custom emoji with id `emoji_id`, shown instead of `fallback` (an emoji)."
  @spec custom_emoji(String.t(), integer()) :: t()
  def custom_emoji(fallback, emoji_id) when is_integer(emoji_id),
    do: wrap(:custom_emoji, fallback, %{id: [{:text, "#{emoji_id}"}]})

  defp wrap(kind, content, attrs \\ %{}), do: render([{kind, attrs, [{:value, content}]}])

  @doc """
  Parses Markdown at run time. Bad markup is an error (`type: :invalid_markup`), never dropped.

  ## Examples

      iex> {:ok, text} = Telixir.Text.markdown("**Found** 2 homes")
      iex> text.entities
      [%Telixir.Entity{type: :bold, offset: 0, length: 5}]
      iex> {:error, %Telixir.Error{type: :invalid_markup, message: message}} = Telixir.Text.markdown("**oops")
      iex> message
      "Markdown: unclosed **"

  """
  @spec markdown(String.t()) :: {:ok, t()} | {:error, Telixir.Error.t()}
  def markdown(markdown) when is_binary(markdown), do: parse(Markdown, markdown, "Markdown")

  @doc "Like `markdown/1`, but returns the text or raises `Telixir.Error`."
  @spec markdown!(String.t()) :: t()
  def markdown!(markdown), do: ok!(markdown(markdown))

  @doc """
  Parses HTML at run time. Bad markup is an error (`type: :invalid_markup`), never dropped.

  ## Examples

      iex> {:ok, text} = Telixir.Text.html("<i>Hi</i> &amp; welcome")
      iex> {text.text, text.entities}
      {"Hi & welcome", [%Telixir.Entity{type: :italic, offset: 0, length: 2}]}

  """
  @spec html(String.t()) :: {:ok, t()} | {:error, Telixir.Error.t()}
  def html(html) when is_binary(html), do: parse(Html, html, "HTML")

  @doc "Like `html/1`, but returns the text or raises `Telixir.Error`."
  @spec html!(String.t()) :: t()
  def html!(html), do: ok!(html(html))

  defp parse(parser, source, name) do
    case parser.parse(source, {}) do
      {:ok, tree} -> {:ok, render(tree)}
      {:error, message} -> {:error, Telixir.Error.new(:invalid_markup, "#{name}: #{message}")}
    end
  end

  defp ok!({:ok, text}), do: text
  defp ok!({:error, error}), do: raise(error)

  @doc """
  A message or text as Markdown, its text escaped: `markdown/1` gives it back.

  ## Examples

      iex> Telixir.Text.to_markdown(Telixir.Text.concat(["a_b ", Telixir.Text.bold("c")]))
      "a_b **c**"

  """
  @spec to_markdown(t() | Telixir.Message.t()) :: String.t()
  def to_markdown(%{text: text, entities: entities}), do: Unparse.markdown(text || "", entities)

  @doc """
  A message or text as HTML, its text escaped: `html/1` gives it back. Safe to show in a page
  as it is: every `<`, `>`, `&` and `"` of the text is escaped.

  ## Examples

      iex> Telixir.Text.to_html(Telixir.Text.concat(["<3 ", Telixir.Text.italic("you")]))
      "&lt;3 <i>you</i>"

  """
  @spec to_html(t() | Telixir.Message.t()) :: String.t()
  def to_html(%{text: text, entities: entities}), do: Unparse.html(text || "", entities)

  @doc ~S"""
  Escapes `text` so Markdown reads it as plain text.

  ## Examples

      iex> Telixir.Text.escape_markdown("**not bold**")
      "\\*\\*not bold\\*\\*"

  """
  @spec escape_markdown(String.t()) :: String.t()
  defdelegate escape_markdown(text), to: Unparse

  @doc "Escapes `text` so HTML reads it as plain text."
  @spec escape_html(String.t()) :: String.t()
  defdelegate escape_html(text), to: Unparse

  @doc ~S"""
  Markdown, parsed at compile time; interpolated values are inserted as plain text (a
  `Telixir.Text` keeps its formatting). See the module docs.

      iex> import Telixir.Text, only: :sigils
      iex> name = "snake_case_fan"
      iex> ~m"Hi **#{name}**".entities
      [%Telixir.Entity{type: :bold, offset: 3, length: 14}]

  """
  defmacro sigil_m({:<<>>, _meta, pieces}, _modifiers),
    do: Sigil.expand(pieces, :markdown, __CALLER__)

  @doc ~S"""
  HTML, parsed at compile time; interpolated values are inserted as plain text (a `Telixir.Text`
  keeps its formatting), also inside attributes. See the module docs.

      iex> import Telixir.Text, only: :sigils
      iex> url = "https://example.com/?a=1&b=2"
      iex> ~h|<a href="#{url}">listing</a>|.entities
      [%Telixir.Entity{type: :text_link, offset: 0, length: 7, url: "https://example.com/?a=1&b=2"}]

  """
  defmacro sigil_h({:<<>>, _meta, pieces}, _modifiers),
    do: Sigil.expand(pieces, :html, __CALLER__)

  defimpl String.Chars do
    @spec to_string(Telixir.Text.t()) :: String.t()
    def to_string(%Telixir.Text{text: text}), do: text
  end
end
