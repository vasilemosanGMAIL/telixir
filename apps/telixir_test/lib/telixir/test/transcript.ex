defmodule Telixir.Test.Transcript do
  @moduledoc """
  The text of a test's conversation, as failed assertions print it: `→` what was sent or
  pressed, `←` what came back (text, media, buttons, a button press's answer), `✎` edits,
  oldest first.

  Texts are shortened to 300 characters and control characters are escaped (`\\n`, `\\e`,
  `\\x01`, C1 controls as `\\u0085`), as are bidirectional formatting characters (`\\u202E`),
  the line and paragraph separators (`\\u2028`, `\\u2029`), Unicode's noncharacters
  (`\\uFFFE`, `\\u{1FFFF}`) and bytes that aren't UTF-8 (`\\xFF`): one event per line,
  nothing that drives a terminal or reorders what it shows, and nothing that makes a JUnit XML
  report invalid (XML 1.0 forbids most control characters, even escaped, and the
  noncharacters U+FFFE and U+FFFF).
  """

  alias Telixir.Test.Transcript.Redaction
  alias Telixir.Test.Transcript.Text

  @typedoc "One line of the transcript."
  @type event ::
          {:sent, String.t()}
          | {:received, Telixir.Message.t()}
          | {:edited, Telixir.Message.t()}
          | {:sent_edit, Telixir.Message.t()}
          | {:pressed, String.t()}
          | {:answered, Telixir.CallbackAnswer.t()}

  @doc """
  The transcript of `events` (oldest first) in `label`. `:redact` masks every displayed
  text before truncation/escaping. A faulty redactor raises a generic `ArgumentError`.

      Telixir.Test.Transcript.format("@bot", [{:sent, "private"}], redact: fn _text -> "[masked]" end)
  """
  @spec format(String.t(), [event()], keyword()) :: String.t()
  def format(label, events, opts \\ []) do
    {safe_label, safe_events} = Redaction.prepare(label, events, opts)
    render(safe_label, safe_events)
  end

  defp render(label, events) do
    lines = if events == [], do: ["  (nothing yet)"], else: Enum.map(events, &line/1)
    Enum.join(["Conversation with #{label}, oldest first:" | lines], "\n")
  end

  defp line({:sent, text}) do
    summary =
      text
      |> Text.shorten()
      |> Text.printable()

    "  → " <> summary
  end

  defp line({:pressed, label}), do: "  → (pressed #{Text.quoted(label)})"
  defp line({:received, message}), do: "  ← " <> describe(message)
  defp line({:edited, message}), do: "  ✎ " <> describe(message)
  defp line({:sent_edit, message}), do: "  → (edit ##{message.id}) " <> describe(message)

  defp line({:answered, %Telixir.CallbackAnswer{text: text}}),
    do: "  ← (answer #{Text.summary(text || "")})"

  @doc """
  A message in one line: its text (shortened to 300 characters), media and button labels.

  ## Examples

      iex> Telixir.Test.Transcript.describe(%Telixir.Message{id: 1, chat_id: 7, text: "Hi", media: %Telixir.Photo{id: 2}})
      ~s("Hi" [photo])

  """
  @spec describe(Telixir.Message.t()) :: String.t()
  def describe(%Telixir.Message{} = message) do
    text = Text.summary(message.text || "")
    labels = for label <- Telixir.Button.labels(message.buttons), do: Text.printable(label)
    buttons = if labels == [], do: "", else: " [buttons: #{Enum.join(labels, " | ")}]"
    text <> media(message.media) <> buttons
  end

  @doc """
  Exports ordered events as JSON (default) or a map with `format: :map`. Uses an explicit
  set of fields, never clients, sessions, raw objects, access hashes or callback data.
  Text summaries are shortened to 300 characters and unsafe controls are escaped.

      json = Telixir.Test.Transcript.export("@bot", [{:sent, "/help"}])
      %{"version" => 1} = JSON.decode!(json)

  Options: `:format` (`:json` or `:map`), `:redact` (an arity-one function returning a string,
  applied to every text field before truncation/escaping). The default keeps conversation
  text; supply a redactor for personal data or application secrets in CI artifacts.
  """
  @spec export(String.t(), [event()], keyword()) :: String.t() | map()
  defdelegate export(label, events, opts \\ []), to: Telixir.Test.Transcript.Export

  defp media(nil), do: ""
  defp media(%Telixir.Photo{}), do: " [photo]"
  defp media(%Telixir.Document{file_name: nil}), do: " [file]"
  defp media(%Telixir.Document{file_name: name}), do: " [file #{Text.printable(name)}]"
  defp media(%{_: kind}), do: " [#{kind}]"
end
