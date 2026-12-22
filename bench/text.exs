# Formatting (Telixir.Text): parsing Markdown and HTML at run time, rendering a sigil whose markup
# was parsed at compile time, the builders, turning a message back into markup, and counting
# UTF-16 code units (every offset Telegram sees) next to converting with :unicode.
#
#     mix run bench/text.exs
#
# The message is a typical agent message: about 160 characters with bold, italic, code, a
# link, underline and a one-line quote.
import Telixir.Text, only: :sigils

alias Telixir.Client.Text.UTF16

markdown =
  "**New listing** in __Utrecht__: 3 rooms, `€ 1.950` a month. " <>
    "[Details](https://example.com/h/12), viewing at --15:00--.\n> Ana: is it still free?"

html =
  "<b>New listing</b> in <i>Utrecht</i>: 3 rooms, <code>€ 1.950</code> a month. " <>
    ~s(<a href="https://example.com/h/12">Details</a>, viewing at <u>15:00</u>.\n) <>
    "<blockquote>Ana: is it still free?</blockquote>"

message = Telixir.Text.markdown!(markdown)
^message = Telixir.Text.html!(html)
name = "snake_case **Ana** <b>"
url = "https://example.com/h/12"
ascii = String.duplicate("Viewing at 15:00 in Utrecht, see the listing. ", 25)
mixed = String.duplicate("Bezichtiging om 15:00 👍 café ", 40)

Benchee.run(
  %{
    "Telixir.Text.markdown/1 (run-time parse)" => fn -> Telixir.Text.markdown(markdown) end,
    "Telixir.Text.html/1 (run-time parse)" => fn -> Telixir.Text.html(html) end,
    "~m sigil, 2 values (parsed at compile time)" => fn ->
      ~m"**New listing** for #{name}: [details](#{url}), viewing at --15:00--"
    end,
    "builders: concat, bold, link" => fn ->
      Telixir.Text.concat(["New listing for ", Telixir.Text.bold(name), ": ", Telixir.Text.link("details", url)])
    end,
    "Telixir.Text.to_markdown/1" => fn -> Telixir.Text.to_markdown(message) end,
    "Telixir.Text.to_html/1" => fn -> Telixir.Text.to_html(message) end,
    "UTF16.length/1, 1.1 KB ASCII" => fn -> UTF16.length(ascii) end,
    "UTF16.length/1, 1.2 KB mixed (emoji, accents)" => fn -> UTF16.length(mixed) end,
    ":unicode to UTF-16, 1.2 KB mixed" => fn ->
      div(byte_size(:unicode.characters_to_binary(mixed, :utf8, :utf16)), 2)
    end
  },
  time: 3,
  warmup: 1,
  memory_time: 1,
  print: [fast_warning: false]
)
