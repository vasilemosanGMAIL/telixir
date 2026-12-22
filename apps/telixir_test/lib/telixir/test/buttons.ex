defmodule Telixir.Test.Buttons do
  # Each helper works on a live chat and on a Telixir.Test.Fake one (`fake:` in
  # Telixir.Test.Case):
  # the count is the two backends, and splitting by backend would split the public module.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  Pressing buttons in a `Telixir.Test.Case` test, imported in its tests: `click!/3` presses one
  under a message, paced and recorded in the test's chat, and fails the test with the
  conversation so far when it can't.
  """

  alias Telixir.Test.Chat
  alias Telixir.Test.Fake

  @doc """
  Presses a button under `message` (its label, `{row, column}` or the `Telixir.Button`), as
  `Telixir.click/3` does, and records it in the test's chat, with the bot's answer. Returns what
  `Telixir.click/3` returns: the `Telixir.CallbackAnswer` of a callback button (check it with
  `Telixir.Test.Assertions.assert_answer/2`), or the message a keyboard button sent. Pipes after
  `Telixir.Test.Assertions.assert_reply/3`:

      chat |> assert_reply(~r/Choose/) |> click!("House")

  On a fake (`Telixir.Test.Case`'s `:fake`), the test's user presses it (`Telixir.Test.Fake.click/4`,
  which also takes `:phone` and `:location`); a callback button the bot doesn't answer
  within `:timeout` ms (default 1000) fails, as it does live.
  """
  @spec click!(Telixir.Message.t(), Telixir.button(), keyword()) ::
          Telixir.CallbackAnswer.t() | Telixir.Message.t()
  def click!(%Telixir.Message{} = message, button, opts \\ []) do
    chat = Process.get(Chat)
    if chat, do: :ok = Chat.pace(chat)
    request_opts = if chat, do: Chat.request_options(chat, opts), else: opts
    result = press(chat, message, button, request_opts)
    if chat, do: :ok = Chat.record(chat, {:pressed, label(button)})
    pressed(chat, result, button)
  end

  defp press(%Chat{fake: {fake, user}}, message, button, opts) do
    case Fake.click(fake, message, button, Keyword.put_new(opts, :from, user)) do
      nil -> {:error, "the bot didn't answer"}
      result -> {:ok, result}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp press(_chat, message, button, opts), do: Telixir.click(message, button, opts)

  defp pressed(chat, {:ok, %Telixir.CallbackAnswer{} = answer}, _button) do
    if chat, do: :ok = Chat.record(chat, {:answered, answer})
    answer
  end

  defp pressed(_chat, {:ok, result}, _button), do: result

  defp pressed(nil, {:error, error}, _button),
    do: raise(ExUnit.AssertionError, message: reason(error))

  defp pressed(chat, {:error, error}, button),
    do: Chat.fail!(chat, "pressing #{inspect(label(button))} failed: #{reason(error)}")

  defp reason(message) when is_binary(message), do: message
  defp reason(error), do: Exception.message(error)

  defp label(%Telixir.Button{text: text}), do: text
  defp label({row, column}), do: "button at row #{row}, column #{column}"
  defp label(text), do: text
end
