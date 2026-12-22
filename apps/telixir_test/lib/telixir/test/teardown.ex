defmodule Telixir.Test.Teardown do
  @moduledoc false

  alias Telixir.Test.Chat

  @doc false
  @spec register(Chat.t(), (Chat.t() -> term())) :: :ok
  def register(%Chat{fake: nil} = chat, callback) when is_function(callback, 1) do
    ExUnit.Callbacks.on_exit(fn -> run(chat, callback) end)
  end

  def register(%Chat{}, _callback),
    do: raise(ArgumentError, "on_exit_chat requires a live chat and an arity-one callback")

  @doc false
  @spec run(Chat.t(), (Chat.t() -> result)) :: result when result: term()
  def run(chat, callback) do
    original = chat.conversation
    :ok = Telixir.Conversation.close(original)
    opts = Chat.request_options(chat, timeout: original.timeout)

    case Telixir.Conversation.open(original.client, original.peer, opts) do
      {:ok, conversation} ->
        fresh = %{chat | conversation: conversation}
        _previous = Process.put(Chat, fresh)

        try do
          callback.(fresh)
        after
          Telixir.Conversation.close(conversation)
          Process.delete(Chat)
        end

      {:error, error} ->
        Chat.fail!(chat, "opening the teardown conversation failed: #{Exception.message(error)}")
    end
  end
end
