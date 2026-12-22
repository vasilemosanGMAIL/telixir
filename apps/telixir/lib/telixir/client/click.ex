defmodule Telixir.Client.Click do
  @moduledoc """
  The function behind `Telixir.click/3`: finds a button under a message and presses it, in the
  caller's process.

    * a `:callback` button asks the bot (`messages.getBotCallbackAnswer`) and returns its
      `Telixir.CallbackAnswer`
    * a `:url`, `:login_url` or `:web_app` button returns its URL in a `Telixir.CallbackAnswer`,
      without a request
    * a reply-keyboard `:text` button sends its label to the chat, as tapping it does, and
      returns the sent `Telixir.Message`
    * anything else (games, payments, sharing a phone, ...) is an error: a client can't press
      it the way an app does
  """

  alias Telixir.Client.Messages
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @typedoc "Which button: its label, `{row, column}` (from 0), or the `Telixir.Button` itself."
  @type target :: String.t() | {non_neg_integer(), non_neg_integer()} | Telixir.Button.t()

  @doc "See `Telixir.click/3`."
  @spec click(Telixir.Message.t(), target(), keyword()) ::
          {:ok, Telixir.CallbackAnswer.t() | Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def click(%Telixir.Message{} = message, target, opts \\ []) do
    opts = Keyword.validate!(opts, [:timeout])

    with {:ok, button} <- find(message, target) do
      press(message, button, opts[:timeout] || @default_timeout)
    end
  end

  defp find(message, target) do
    case Telixir.Button.find(message.buttons, target) do
      nil -> not_found(message, target)
      button -> {:ok, button}
    end
  end

  # Button labels come from the bot, not from users: they help find a typo.
  defp not_found(message, target) do
    which = if is_tuple(target), do: "at #{inspect(target)}", else: inspect(target)
    labels = Telixir.Button.labels(message.buttons)

    has =
      if labels == [],
        do: "it has none",
        else: "it has #{inspect(labels)}"

    {:error, Telixir.Error.new(:button_not_found, "no button #{which} under the message; #{has}")}
  end

  defp press(message, %Telixir.Button{type: :callback, data: data}, timeout) do
    deadline = Requests.deadline(timeout)

    with {:ok, {input, _chat_id}} <-
           Resolver.resolve(message.client, message, Requests.left(deadline)) do
      request = %{
        _: :"messages.getBotCallbackAnswer",
        peer: input,
        msg_id: message.id,
        data: data
      }

      with {:ok, answer} <-
             Requests.invoke(message.client, request, timeout: Requests.left(deadline)) do
        {:ok, answer(answer)}
      end
    end
  end

  defp press(_message, %Telixir.Button{type: type, url: url}, _timeout)
       when type in [:url, :login_url, :web_app],
       do: {:ok, %Telixir.CallbackAnswer{url: url}}

  defp press(message, %Telixir.Button{type: :text, text: text}, timeout),
    do: Messages.send_message(message.client, message, text, timeout: timeout)

  defp press(_message, %Telixir.Button{type: type}, _timeout) do
    message = "a #{type} button can't be pressed by a client"
    {:error, Telixir.Error.new(:button_unsupported, message)}
  end

  defp answer(%{_: :"messages.botCallbackAnswer"} = answer) do
    %Telixir.CallbackAnswer{
      text: Map.get(answer, :message),
      url: Map.get(answer, :url),
      alert?: Map.get(answer, :alert) == true
    }
  end
end
