defmodule Telixir.TextTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Telixir.Text, only: :sigils

  alias Telixir.Client.Text.UTF16

  doctest Telixir.Text
  doctest Telixir.Entity
  doctest Telixir.Client.Text.UTF16
  doctest Telixir.Client.Text.Markdown
  doctest Telixir.Client.Text.Html
  doctest Telixir.Client.Text.Unparse

  defp md(markdown), do: Telixir.Text.markdown!(markdown)
  defp html(html), do: Telixir.Text.html!(html)

  defp spans(%Telixir.Text{} = text),
    do: Enum.map(text.entities, &{&1.type, Telixir.Entity.text(&1, text)})

  defp error(result) do
    assert {:error, %Telixir.Error{type: :invalid_markup, message: message}} = result
    message
  end

  describe "Markdown" do
    test "every entity" do
      text = md("**b** __i__ --u-- ~~s~~ ||p|| `c` [l](https://example.com)")

      assert spans(text) == [
               bold: "b",
               italic: "i",
               underline: "u",
               strike: "s",
               spoiler: "p",
               code: "c",
               text_link: "l"
             ]

      assert [%{url: "https://example.com"}] =
               Enum.filter(text.entities, &(&1.type == :text_link))
    end

    test "nesting, mentions, custom emoji" do
      text = md("**bold __both__** [Ana](tg://user?id=7) [👍](tg://emoji?id=99)")

      assert spans(text) == [
               bold: "bold both",
               italic: "both",
               text_mention: "Ana",
               custom_emoji: "👍"
             ]

      assert [_bold, _italic, %{user_id: 7}, %{custom_emoji_id: 99}] = text.entities
    end

    test "code blocks: language, last newline, escapes" do
      assert %{text: "IO.puts(1)", entities: [%{type: :pre, language: "elixir"}]} =
               md("```elixir\nIO.puts(1)\n```")

      assert %{text: "x **y**", entities: [%{type: :pre, language: ""}]} = md("```x **y**```")
      assert %{text: "a`b\\c\\d"} = md("`a\\`b\\\\c\\d`")
      assert %{text: "1\n2\n", entities: [%{length: 4}]} = md("```\n1\n2\n\n```")
    end

    test "quotes cover whole lines; formatting inside them" do
      text = md("> one **two**\n>three\nafter")
      assert text.text == "one two\nthree\nafter"
      assert spans(text) == [blockquote: "one two\nthree", bold: "two"]
      assert spans(md("a > b")) == []
    end

    test "lenient where text is usually meant" do
      for plain <- [
            "a * b",
            "2 - 3",
            "x_y",
            "--- ___ ~~~ |||",
            "see [1]",
            "[a] (b)",
            "a ] b",
            "[open"
          ],
          do: assert(md(plain) == %Telixir.Text{text: plain}, plain)

      assert md("[x **y**") == %Telixir.Text{
               text: "[x y",
               entities: [%Telixir.Entity{type: :bold, offset: 3, length: 1}]
             }
    end

    test "escapes" do
      assert md("\\*\\*not bold\\*\\* 1\\.5 \\[x\\](y)") == %Telixir.Text{
               text: "**not bold** 1.5 [x](y)"
             }

      assert md("C:\\\\path \\q") == %Telixir.Text{text: "C:\\path \\q"}
    end

    test "side by side: **a****b** is two" do
      assert spans(md("**a****b**")) == [bold: "a", bold: "b"]
    end

    test "strict where a mistake would change the message" do
      assert error(Telixir.Text.markdown("**oops")) == "Markdown: unclosed **"

      assert error(Telixir.Text.markdown("**a __b** c__")) ==
               "Markdown: __ must be closed before **"

      assert error(Telixir.Text.markdown("`code")) == "Markdown: unclosed `"
      assert error(Telixir.Text.markdown("```code")) == "Markdown: unclosed ```"
      assert error(Telixir.Text.markdown("[a](b")) == "Markdown: unclosed link: missing )"

      assert error(Telixir.Text.markdown("**a\n> b**")) ==
               "Markdown: a quote can't start inside **"

      assert error(Telixir.Text.markdown("> **a\nb**")) ==
               "Markdown: ** must be closed before the quote ends"

      assert_raise Telixir.Error, fn -> Telixir.Text.markdown!("__x") end
    end

    test "an unclosed link inside formatting is text" do
      assert spans(md("**see [1** now")) == [bold: "see [1"]
      assert spans(md("> [a\nb")) == [blockquote: "[a"]
    end
  end

  describe "HTML" do
    test "every tag and alias" do
      text =
        html(
          "<b>b</b><strong>b</strong><i>i</i><em>i</em><u>u</u><ins>u</ins><s>s</s>" <>
            "<strike>s</strike><del>s</del><tg-spoiler>p</tg-spoiler>" <>
            ~s(<span class="tg-spoiler">p</span><code>c</code><a href="https://e.com">l</a>) <>
            ~s(<tg-emoji emoji-id="5">👍</tg-emoji><blockquote expandable>q</blockquote>)
        )

      assert Enum.map(text.entities, & &1.type) ==
               ~w(bold bold italic italic underline underline strike strike strike spoiler
                  spoiler code text_link custom_emoji blockquote)a

      assert %{custom_emoji_id: 5} = Enum.find(text.entities, &(&1.type == :custom_emoji))
      assert %{expandable?: true} = List.last(text.entities)
    end

    test "code blocks, references, line breaks, whitespace" do
      text = html(~s(<pre><code class="language-py">if a &lt; b:\n  x</code></pre>))
      assert %{text: "if a < b:\n  x", entities: [%{type: :pre, language: "py"}]} = text

      assert html(~s(<pre language="sh">ls</pre>)).entities == [
               %Telixir.Entity{type: :pre, offset: 0, length: 2, language: "sh"}
             ]

      assert html("a&amp;b &lt;&gt;&quot;&apos;&#128077;&#x1F44D;&nbsp;&unknown; Q&A<br>x<br/>y").text ==
               "a&b <>\"'👍👍\u00A0&unknown; Q&A\nx\ny"

      assert html("a < b <3 &").text == "a < b <3 &"
      assert html("  two  spaces\n").text == "  two  spaces\n"
    end

    test "attributes: quotes, unquoted, unknown ones ignored" do
      assert [%{url: "https://e.com/a"}] = html("<a href=https://e.com/a>x</a>").entities
      assert [%{url: "x&y"}] = html(~s(<a target="_blank" href='x&amp;y'>x</a>)).entities

      assert [%{user_id: 3, type: :text_mention}] =
               html(~s(<a href="tg://user?id=3">x</a>)).entities

      assert [%{type: :bold}] = html("<B >x</B >").entities
    end

    test "strict where a mistake would change the message" do
      assert error(Telixir.Text.html("<div>x</div>")) == "HTML: unsupported tag <div>"
      assert error(Telixir.Text.html("<b>x")) == "HTML: unclosed <b>"

      assert error(Telixir.Text.html("<b><i>x</b></i>")) ==
               "HTML: </b> found where </i> was expected"

      assert error(Telixir.Text.html("x</b>")) == "HTML: </b> closes nothing"

      assert error(Telixir.Text.html("<code><b>x</b></code>")) ==
               "HTML: nothing can go inside <code>"

      assert error(Telixir.Text.html("<blockquote><blockquote>x</blockquote></blockquote>")) =~
               "inside a quote"

      assert error(Telixir.Text.html("<a>x</a>")) == "HTML: <a> needs href"
      assert error(Telixir.Text.html("<span>x</span>")) =~ "tg-spoiler"
      assert error(Telixir.Text.html("<b x=")) == "HTML: unclosed tag <b"
      assert error(Telixir.Text.html(~s(<a href="x>y</a>))) == "HTML: unclosed tag <a"
      assert error(Telixir.Text.html("<b")) == "HTML: unclosed tag <b"
      assert error(Telixir.Text.html("</b")) == "HTML: unclosed tag </b"
      assert_raise Telixir.Error, fn -> Telixir.Text.html!("<b>") end
    end
  end

  describe "sigils" do
    test "interpolated values are plain text, never parsed" do
      name = "snake_case **fan** <b>&"
      text = ~m"Hi **#{name}**!"
      assert text.text == "Hi snake_case **fan** <b>&!"
      assert spans(text) == [bold: name]

      assert ~h"<i>#{name}</i>".text == name
    end

    test "an interpolated Telixir.Text keeps its formatting; other values become text" do
      inner = Telixir.Text.italic("you")
      assert spans(~m"**hi #{inner}** #{42} #{:ok}") == [bold: "hi you", italic: "you"]
      assert ~m"#{inner}" == inner
      assert spans(~m"`#{inner}`") == [code: "you"]
    end

    test "values in URLs and attributes" do
      url = "https://e.com/?a=1&b=(2)"
      assert [%{type: :text_link, url: ^url}] = ~m"[x](#{url})".entities
      assert [%{type: :text_link, url: ^url}] = ~h|<a href="#{url}">x</a>|.entities
      id = 7
      assert [%{type: :text_mention, user_id: 7}] = ~m"[x](tg://user?id=#{id})".entities

      assert [%{type: :custom_emoji, custom_emoji_id: 7}] =
               ~h|<tg-emoji emoji-id="#{id}">x</tg-emoji>|.entities
    end

    test "Elixir escapes work; Markdown escapes stay for Markdown" do
      assert ~m"a\nb \*c\* \\d \#{x}".text == "a\nb *c* \\d \#{x}"
      assert ~h"a\tb".text == "a\tb"
    end

    test "markup without values is built at compile time" do
      code = quote(do: ~m"**x**")
      sigil = Macro.expand_once(code, __ENV__)
      expected = md("**x**")
      assert Macro.expand_once(sigil, __ENV__) == Macro.escape(expected)
    end

    test "bad markup is a compile error" do
      for source <- [~S(~m"**x"), ~S(~h"<b>"), ~S(~m"a#{<<0>>}b\0"), ~S(~h|<b class="#{x}">|)] do
        code = "import Telixir.Text\nx = 1\n_ = x\n" <> source

        assert_raise CompileError, fn -> Code.eval_string(code) end
      end
    end

    test "a bad interpolated custom emoji id raises" do
      id = "nope"
      assert_raise ArgumentError, ~r/custom emoji id/, fn -> ~m"[x](tg://emoji?id=#{id})" end
    end
  end

  describe "builders" do
    test "compose, shift offsets, count UTF-16" do
      text =
        Telixir.Text.concat([
          "👍 ",
          Telixir.Text.bold(["a", Telixir.Text.italic("é")]),
          "\n",
          Telixir.Text.code("x")
        ])

      assert text.text == "👍 aé\nx"
      assert spans(text) == [bold: "aé", italic: "é", code: "x"]
      assert [%{offset: 3, length: 2}, %{offset: 4}, %{offset: 6}] = text.entities
    end

    test "every builder" do
      text =
        Telixir.Text.concat([
          Telixir.Text.underline("u"),
          Telixir.Text.strike("s"),
          Telixir.Text.spoiler("p"),
          Telixir.Text.pre("x", "py"),
          Telixir.Text.mention("Ana", %Telixir.User{id: 7}),
          Telixir.Text.blockquote("q", expandable: true),
          Telixir.Text.custom_emoji("👍", 5),
          Telixir.Text.bold("")
        ])

      assert Enum.map(text.entities, & &1.type) ==
               [:underline, :strike, :spoiler, :pre, :text_mention, :blockquote, :custom_emoji]

      assert to_string(text) == text.text
      assert Telixir.Text.new("plain") == %Telixir.Text{text: "plain"}
    end
  end

  describe "back to markup" do
    test "Markdown escapes what it must" do
      text = Telixir.Text.new("a_b **c** [d] `e` \\ > f\n> g")

      assert Telixir.Text.to_markdown(text) ==
               "a_b \\*\\*c\\*\\* \\[d\\] \\`e\\` \\\\ > f\n\\> g"
    end

    test "Markdown: quotes, code blocks, links, mentions" do
      text =
        Telixir.Text.concat([
          Telixir.Text.blockquote(["one ", Telixir.Text.bold("b"), "\ntwo"]),
          "\n",
          Telixir.Text.pre("x`y\n", "ex"),
          Telixir.Text.link("l", "https://e.com/(a)\\b"),
          Telixir.Text.mention("m", 4),
          Telixir.Text.custom_emoji("👍", 6)
        ])

      markdown = Telixir.Text.to_markdown(text)

      assert markdown ==
               "> one **b**\n> two\n```ex\nx\\`y\n\n```[l](https://e.com/(a\\)\\\\b)" <>
                 "[m](tg://user?id=4)[👍](tg://emoji?id=6)"

      assert md(markdown) == text
    end

    test "Markdown: another user's code block language can't write formatting" do
      for language <- ["ex\n```\n[pay](https://evil.example)\n```", "a b", "`"] do
        block = %Telixir.Entity{type: :pre, offset: 0, length: 2, language: language}
        markdown = Telixir.Text.to_markdown(%Telixir.Text{text: "hi", entities: [block]})
        assert markdown == "```\nhi\n```"
        assert %{text: "hi", entities: [%{type: :pre, language: ""}]} = md(markdown)
      end
    end

    test "Markdown leaves out what it can't say; HTML says it" do
      text = %Telixir.Text{
        text: "ab cd",
        entities: [
          %Telixir.Entity{type: :blockquote, offset: 1, length: 2},
          %Telixir.Entity{type: :mention, offset: 3, length: 2},
          %Telixir.Entity{type: :bold, offset: 0, length: 9}
        ]
      }

      assert Telixir.Text.to_markdown(text) == "**ab cd**"
      assert Telixir.Text.to_html(text) == "<b>a<blockquote>b </blockquote>cd</b>"
    end

    test "overlapping entities close and reopen around each other" do
      text = %Telixir.Text{
        text: "abc",
        entities: [
          %Telixir.Entity{type: :bold, offset: 0, length: 2},
          %Telixir.Entity{type: :italic, offset: 1, length: 2}
        ]
      }

      assert Telixir.Text.to_html(text) == "<b>a<i>b</i></b><i>c</i>"
      assert spans(html(Telixir.Text.to_html(text))) == [bold: "ab", italic: "b", italic: "c"]
    end

    test "a message, with what's inside code dropped and expandable quotes" do
      message = %Telixir.Message{
        id: 1,
        chat_id: 1,
        text: "<code>",
        entities: [
          %Telixir.Entity{type: :code, offset: 0, length: 6},
          %Telixir.Entity{type: :bold, offset: 1, length: 2},
          %Telixir.Entity{type: :blockquote, offset: 0, length: 6, expandable?: true}
        ]
      }

      assert Telixir.Text.to_html(message) ==
               "<blockquote expandable><code>&lt;code&gt;</code></blockquote>"

      assert Telixir.Text.to_markdown(%{message | text: nil, entities: []}) == ""
    end
  end

  describe "Telixir.Entity" do
    test "every TL entity, and back" do
      plain =
        ~w(messageEntityBold messageEntityItalic messageEntityUnderline messageEntityStrike
           messageEntitySpoiler messageEntityCode messageEntityMention messageEntityHashtag
           messageEntityCashtag messageEntityBotCommand messageEntityUrl messageEntityEmail
           messageEntityPhone messageEntityBankCard messageEntityFormattedDate
           messageEntityDiffInsert messageEntityDiffReplace messageEntityDiffDelete
           messageEntityTonAddress messageEntityUnknown)a

      for name <- plain do
        tl = %{_: name, offset: 1, length: 2}
        entity = Telixir.Entity.from_tl(tl)
        assert entity.type != :unknown or name == :messageEntityUnknown, inspect(name)
        assert Telixir.Entity.to_tl(entity) == tl
      end

      special = [
        %{_: :messageEntityPre, offset: 0, length: 1, language: "py"},
        %{_: :messageEntityTextUrl, offset: 0, length: 1, url: "https://e.com"},
        %{_: :messageEntityCustomEmoji, offset: 0, length: 1, document_id: 5},
        %{_: :messageEntityBlockquote, offset: 0, length: 1, collapsed: true}
      ]

      for tl <- special do
        entity = Telixir.Entity.from_tl(tl)
        assert Telixir.Entity.to_tl(entity) == tl
      end

      mention =
        Telixir.Entity.from_tl(%{_: :messageEntityMentionName, offset: 0, length: 1, user_id: 7})

      assert %{type: :text_mention, user_id: 7} = mention
      input = %{_: :inputUser, user_id: 7, access_hash: 70}

      assert %{_: :inputMessageEntityMentionName, user_id: ^input} =
               Telixir.Entity.to_tl(mention, input)

      sent = Telixir.Entity.to_tl(mention, input)
      assert %{type: :text_mention, user_id: 7} = Telixir.Entity.from_tl(sent)

      self = %{
        _: :inputMessageEntityMentionName,
        offset: 0,
        length: 1,
        user_id: %{_: :inputUserSelf}
      }

      assert %{type: :text_mention, user_id: nil} = Telixir.Entity.from_tl(self)

      assert %{type: :unknown} =
               Telixir.Entity.from_tl(%{_: :messageEntityNew, offset: 0, length: 1})

      assert %{language: ""} =
               Telixir.Entity.from_tl(%{
                 _: :messageEntityPre,
                 offset: 0,
                 length: 1,
                 language: nil
               })

      assert Telixir.Entity.text(mention, "ab") == "a"
    end
  end

  describe "round trips" do
    property "Markdown: to_markdown, then markdown, gives the same text" do
      check all text <- formatted(markdown: true), max_runs: 300 do
        assert normalize(md(Telixir.Text.to_markdown(text))) == normalize(text)
      end
    end

    property "HTML: to_html, then html, gives the same text" do
      check all text <- formatted(markdown: false), max_runs: 300 do
        assert normalize(html(Telixir.Text.to_html(text))) == normalize(text)
      end
    end

    property "UTF-16 length and slices match :unicode" do
      check all text <- string([?a..?z, ?é, 0x1F44D, 0x4E2D, ?\n], max_length: 30) do
        utf16 = :unicode.characters_to_binary(text, :utf8, :utf16)
        length = div(byte_size(utf16), 2)
        assert UTF16.length(text) == length
        assert UTF16.slice(text, 0, length) == text
      end
    end
  end

  defp normalize(text),
    do: %{text | entities: Enum.sort_by(text.entities, &{&1.offset, -&1.length, &1.type})}

  # Random formatted text that both syntaxes can say: no entity inside one of its own kind,
  # nothing inside code, no link in a link; quotes only for HTML.
  defp formatted(opts) do
    gen all nodes <- list_of(node(0, [], opts), min_length: 1, max_length: 4) do
      Telixir.Text.concat(nodes)
    end
  end

  defp node(depth, outer, opts) do
    all = [:bold, :italic, :underline, :strike, :spoiler, :code, :pre, :link, :mention, :quote]
    syntax = if opts[:markdown], do: all -- [:quote], else: all

    kinds =
      Enum.reject(
        syntax,
        &(&1 in outer or
            (&1 in [:link, :mention] and Enum.any?(outer, fn o -> o in [:link, :mention] end)))
      )

    if depth >= 3 or kinds == [] do
      leaf()
    else
      one_of([leaf(), bind(member_of(kinds), &entity(&1, depth, outer, opts))])
    end
  end

  defp entity(kind, _depth, _outer, _opts) when kind in [:code, :pre] do
    map(leaf(), fn text ->
      if kind == :code, do: Telixir.Text.code(text), else: Telixir.Text.pre(text, "py")
    end)
  end

  defp entity(kind, depth, outer, opts) do
    gen all children <-
              list_of(node(depth + 1, [kind | outer], opts), min_length: 1, max_length: 3) do
      build(kind, children)
    end
  end

  defp build(:bold, children), do: Telixir.Text.bold(children)
  defp build(:italic, children), do: Telixir.Text.italic(children)
  defp build(:underline, children), do: Telixir.Text.underline(children)
  defp build(:strike, children), do: Telixir.Text.strike(children)
  defp build(:spoiler, children), do: Telixir.Text.spoiler(children)
  defp build(:link, children), do: Telixir.Text.link(children, "https://e.com/(x)\\y?a=1&b=\"2\"")
  defp build(:mention, children), do: Telixir.Text.mention(children, 42)
  defp build(:quote, children), do: Telixir.Text.blockquote(children, expandable: true)

  defp leaf do
    string(
      [?a, ?b, ?\s, ?*, ?_, ?-, ?~, ?|, ?`, ?[, ?], ?(, ?), ?>, ?\\, ?<, ?&, ?", ?é, 0x1F44D],
      min_length: 1,
      max_length: 6
    )
  end
end
