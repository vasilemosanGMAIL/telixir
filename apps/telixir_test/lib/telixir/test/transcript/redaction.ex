defmodule Telixir.Test.Transcript.Redaction do
  @moduledoc false

  alias Telixir.Test.Transcript.Text

  @doc false
  @spec prepare(binary(), [tuple()], keyword()) :: {binary(), [tuple()]}
  def prepare(label, events, opts) do
    opts = Keyword.validate!(opts, redact: nil)

    safe_label =
      label
      |> Text.redact(opts[:redact])
      |> Text.printable()

    {safe_label, events(events, opts[:redact])}
  end

  @doc false
  @spec events([tuple()], (binary() -> binary()) | nil) :: [tuple()]
  def events(events, nil), do: events
  def events(events, redact), do: Enum.map(events, &event(&1, redact))

  defp event({kind, text}, redact) when kind in [:sent, :pressed],
    do: {kind, Text.redact(text, redact)}

  defp event({:answered, %Telixir.CallbackAnswer{} = answer}, redact),
    do: {:answered, %{answer | text: Text.redact(answer.text || "", redact)}}

  defp event({kind, %Telixir.Message{} = message}, redact) do
    buttons =
      for row <- message.buttons || [] do
        for button <- row, do: %{button | text: Text.redact(button.text, redact)}
      end

    {kind,
     %{
       message
       | text: Text.redact(message.text || "", redact),
         buttons: buttons,
         media: media(message.media, redact)
     }}
  end

  defp media(%Telixir.Document{file_name: nil} = document, _redact), do: document

  defp media(%Telixir.Document{} = document, redact),
    do: %{document | file_name: Text.redact(document.file_name || "", redact)}

  defp media(other, _redact), do: other
end
