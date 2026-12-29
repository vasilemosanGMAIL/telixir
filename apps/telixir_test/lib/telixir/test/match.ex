defmodule Telixir.Test.Match do
  @moduledoc """
  What a text pattern means, the same in `Telixir.Test.Assertions` and `Telixir.Test.Fake`: a string is
  contained in the text (`""` or `nil` matches no text), a regex matches it, and a function
  of the `Telixir.Message` returns a truthy value.
  """

  @typedoc "What a message must match."
  @type pattern :: String.t() | Regex.t() | (Telixir.Message.t() -> as_boolean(term()))

  @doc """
  `pattern`, checked before any message is read: an `ArgumentError` says what's wrong with it.
  With a chat's `redact`, a function that raises on a message fails the test without its
  exception, which could show the message (a `FunctionClauseError` shows all of it).
  """
  @spec check!(pattern() | nil, (binary() -> binary()) | nil) :: pattern() | nil
  def check!(pattern, redact \\ nil)
  def check!(fun, nil) when is_function(fun, 1), do: fun
  def check!(fun, _redact) when is_function(fun, 1), do: &quiet(fun, &1)
  def check!(%Regex{} = regex, _redact), do: regex
  def check!(text, _redact) when is_binary(text) or is_nil(text), do: text

  # Only its kind: it may be a message, passed by mistake.
  def check!(other, _redact) do
    raise ArgumentError,
          "a pattern is a string, a regex or a function of the message, got #{kind(other)}"
  end

  defp kind(%module{}), do: "a #{inspect(module)}"
  defp kind(list) when is_list(list), do: "a list"
  defp kind(fun) when is_function(fun), do: "a function of another arity"
  defp kind(_other), do: "something else"

  @doc "`expected` for a button press's answer: as `check!/2`, but not a function."
  @spec check_text!(String.t() | Regex.t() | nil) :: :ok
  def check_text!(fun) when is_function(fun) do
    raise ArgumentError, "an answer is matched by a string, a regex or nil, got a function"
  end

  def check_text!(expected) do
    _checked = check!(expected)
    :ok
  end

  defp quiet(fun, message) do
    fun.(message)
  rescue
    error -> fail("the given function raised #{inspect(error.__struct__)}", __STACKTRACE__)
  catch
    kind, _reason -> fail("the given function stopped with #{kind}", __STACKTRACE__)
  end

  # Where it failed, without the arguments a stack trace may carry: they can be the message.
  @spec fail(String.t(), Exception.stacktrace()) :: no_return()
  defp fail(what, stacktrace) do
    places =
      for {module, name, arity, location} <- stacktrace,
          do: {module, name, arity(arity), Keyword.take(location, [:file, :line])}

    reraise ExUnit.AssertionError, [message: what <> "; details omitted"], places
  end

  defp arity(args) when is_list(args), do: length(args)
  defp arity(arity), do: arity

  @doc "Whether `message` matches `pattern`."
  @spec message?(Telixir.Message.t(), pattern()) :: boolean()
  def message?(%Telixir.Message{} = message, fun) when is_function(fun, 1),
    do: fun.(message) not in [nil, false]

  def message?(%Telixir.Message{text: text}, pattern), do: text?(text, pattern)

  @doc "Whether `text` (`nil` for none) matches a string, a regex, or `nil` (no text)."
  @spec text?(String.t() | nil, String.t() | Regex.t() | nil) :: boolean()
  def text?(text, empty) when empty in [nil, ""], do: text in [nil, ""]
  def text?(text, %Regex{} = regex), do: regex?(text || "", regex)
  def text?(text, part) when is_binary(part), do: String.contains?(text || "", part)

  # A regex with the `u` modifier raises on text that isn't UTF-8, showing all of it.
  defp regex?(text, regex) do
    Regex.match?(regex, text)
  rescue
    _error -> fail("#{inspect(regex)} can't be run on the text", __STACKTRACE__)
  end
end
