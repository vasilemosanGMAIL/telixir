defmodule Telixir.Test.Cleanup do
  @moduledoc """
  Deletes what a test left in its chat: the messages it sent and read, the reset's too
  (`Telixir.Test.Chat.message_ids/1`), for everyone where Telegram allows it
  (`Telixir.delete_messages/4`). `Telixir.Test.Case` runs it after each test with `cleanup: true`;
  suites with their own setup call `run/1` before `Telixir.Test.Chat.close/1`.
  """

  alias Telixir.Test.Chat

  require Logger

  @doc "Deletes the chat's noted messages. A failure is logged, not raised: the test already ran."
  @spec run(Chat.t()) :: :ok
  def run(%Chat{conversation: conversation} = chat) do
    ids = Chat.message_ids(chat)

    opts = Chat.request_options(chat)

    case Telixir.delete_messages(conversation.client, conversation.chat_id, ids, opts) do
      {:ok, _count} ->
        :ok

      {:error, %Telixir.Error{message: message}} ->
        diagnostic =
          Chat.diagnostic(chat, "Telixir.Test: couldn't delete the test's messages: #{message}")

        Logger.warning(diagnostic)
    end
  end
end
