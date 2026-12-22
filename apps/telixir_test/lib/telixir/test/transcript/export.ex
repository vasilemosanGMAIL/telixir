defmodule Telixir.Test.Transcript.Export do
  @moduledoc false

  alias Telixir.Test.Transcript.Text

  @doc false
  @spec export(binary(), [tuple()], keyword()) :: binary() | map()
  def export(label, events, opts \\ []) do
    opts = Keyword.validate!(opts, format: :json, redact: fn text -> text end)
    redact = opts[:redact]

    unless is_function(redact, 1),
      do: raise(ArgumentError, "redact must be an arity-one function returning a string")

    entries = Enum.map(events, &export_event(&1, redact))
    data = %{version: 1, chat: safe(label, redact), events: entries}
    encode_export(data, opts[:format])
  end

  defp encode_export(data, :map), do: data
  defp encode_export(data, :json), do: JSON.encode!(data)

  defp encode_export(_data, _format),
    do: raise(ArgumentError, "transcript format must be :json or :map")

  defp export_event({kind, text}, redact) when kind in [:sent, :pressed],
    do: %{type: "#{kind}", text: safe(text, redact)}

  defp export_event({:answered, %Telixir.CallbackAnswer{text: text}}, redact),
    do: %{type: "answered", text: safe(text || "", redact)}

  defp export_event({kind, %Telixir.Message{} = message}, redact) do
    labels = Telixir.Button.labels(message.buttons)

    %{
      type: "#{kind}",
      message_id: message.id,
      text: safe(message.text || "", redact),
      media: export_media(message.media, redact),
      buttons: Enum.map(labels, &safe(&1, redact))
    }
  end

  defp export_media(%Telixir.Photo{}, _redact), do: %{type: "photo"}

  defp export_media(%Telixir.Document{file_name: name}, redact),
    do: %{type: "document", file_name: safe(name || "", redact)}

  defp export_media(nil, _redact), do: nil
  defp export_media(_other, _redact), do: %{type: "other"}

  defp safe(text, redact) do
    text
    |> Text.redact(redact)
    |> Text.shorten()
    |> Text.printable()
  end
end
