defmodule Telixir.Test.Edits do
  @moduledoc false

  alias Telixir.Test.Chat
  alias Telixir.Test.Fake

  @doc false
  @spec edit!(Telixir.Message.t(), String.t() | Telixir.Text.t() | nil, keyword()) ::
          Telixir.Message.t()
  def edit!(message, text, opts) do
    chat = current_chat!()
    check_chat!(chat, message)

    unless Chat.tracked?(chat, message),
      do:
        Chat.fail!(chat, "message is not registered for this test; use Telixir.Test.Chat.track/2")

    :ok = Chat.pace(chat)
    request_opts = Chat.request_options(chat, opts)
    attempted = %{message | text: if(text == nil, do: message.text, else: to_string(text))}
    :ok = Chat.record(chat, {:sent_edit, attempted})

    case revise(chat, message, text, request_opts) do
      {:ok, edited} ->
        :ok = Chat.track(chat, [edited])
        edited

      {:error, error} ->
        Chat.fail!(chat, "editing a message failed: #{Exception.message(error)}")
    end
  end

  defp current_chat! do
    case Process.get(Chat) do
      %Chat{} = chat -> chat
      nil -> raise ArgumentError, "edit! requires a current Telixir.Test.Chat"
    end
  end

  defp check_chat!(%Chat{fake: {fake, user}} = chat, message) do
    actor = Fake.user(fake, user)
    same? = message.client == fake.client and message.chat_id == actor.id
    unless same?, do: Chat.fail!(chat, "editing a message outside the test's chat is refused")
  end

  defp check_chat!(%Chat{conversation: conversation} = chat, message) do
    unless Process.alive?(conversation.pid),
      do: Chat.fail!(chat, "editing a message failed: the conversation has ended")

    same? = message.client == conversation.client and message.chat_id == conversation.chat_id
    unless same?, do: Chat.fail!(chat, "editing a message outside the test's chat is refused")

    unless message.outgoing?,
      do: Chat.fail!(chat, "editing a message not sent by the test account is refused")
  end

  defp revise(%Chat{fake: {fake, user}}, message, text, opts),
    do: Fake.edit(fake, message, text, Keyword.put(opts, :from, user))

  defp revise(%Chat{}, message, text, opts), do: Telixir.edit_message(message, text, opts)
end
