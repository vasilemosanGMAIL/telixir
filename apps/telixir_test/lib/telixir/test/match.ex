defmodule Telixir.Test.Match do
  @moduledoc """
  What a text pattern means, the same in `Telixir.Test.Assertions` and `Telixir.Test.Fake`: a string is
  contained in the text (`""` or `nil` matches no text), a regex matches it, and a function
  of the `Telixir.Message` returns a truthy value.
  """

  @typedoc "What a message must match."
  @type pattern :: String.t() | Regex.t() | (Telixir.Message.t() -> as_boolean(term()))

  @doc "Whether `message` matches `pattern`."
  @spec message?(Telixir.Message.t(), pattern()) :: boolean()
  def message?(%Telixir.Message{} = message, fun) when is_function(fun, 1),
    do: fun.(message) not in [nil, false]

  def message?(%Telixir.Message{text: text}, pattern), do: text?(text, pattern)

  @doc "Whether `text` (`nil` for none) matches a string, a regex, or `nil` (no text)."
  @spec text?(String.t() | nil, String.t() | Regex.t() | nil) :: boolean()
  def text?(text, empty) when empty in [nil, ""], do: text in [nil, ""]
  def text?(text, %Regex{} = regex), do: Regex.match?(regex, text || "")
  def text?(text, part) when is_binary(part), do: String.contains?(text || "", part)
end
