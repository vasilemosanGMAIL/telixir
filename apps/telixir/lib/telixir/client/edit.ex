defmodule Telixir.Client.Edit do
  @moduledoc """
  The function behind `Telixir.edit_message/3`: replaces a message's text, or a media message's
  caption, and its buttons, in the caller's process, and returns the edited `Telixir.Message`
  from Telegram's answer. The message is a `Telixir.Message`, or a `Telixir.Callback` (the message
  whose button was pressed).
  """

  alias Telixir.Client.InputText
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.SendRequest
  alias Telixir.Client.SentMessage

  @default_timeout 30_000
  @options [:parse_mode, :entities, :link_preview, :timeout, :buttons]

  @typedoc "What `Telixir.edit_message/3` edits."
  @type target :: Telixir.Message.t() | Telixir.Callback.t()

  @doc "See `Telixir.edit_message/3`."
  @spec edit_message(target(), InputText.text(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def edit_message(target, text, opts \\ [])
      when is_struct(target, Telixir.Message) or is_struct(target, Telixir.Callback) do
    opts = Keyword.validate!(opts, @options)
    deadline = deadline(opts)

    with {:ok, string, entities} <- InputText.build(target.client, text, opts),
         {:ok, input} <- resolve(target, deadline) do
      send_edit(target, SendRequest.edit(input, id(target), {string, entities}, opts), deadline)
    end
  end

  defp resolve(target, deadline) do
    with {:ok, {input, _chat_id}} <-
           Resolver.resolve(target.client, target, Requests.left(deadline)),
         do: {:ok, input}
  end

  defp send_edit(%{client: client} = target, request, deadline) do
    with {:ok, answer} <- Requests.invoke(client, request, timeout: Requests.left(deadline)),
         do: SentMessage.from_edit_answer(client, answer, id(target))
  end

  defp id(%Telixir.Message{id: id}), do: id
  defp id(%Telixir.Callback{message_id: id}), do: id

  defp deadline(opts) do
    timeout = opts[:timeout] || @default_timeout
    Requests.deadline(timeout)
  end
end
