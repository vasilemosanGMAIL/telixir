defmodule Telixir.Client.CallbackMessage do
  @moduledoc """
  The message a button press (`Telixir.Callback`) was under, behind `Telixir.callback_message/2` and
  `Telixir.reply/3`: fetched from Telegram, or written to, in the caller's process.
  """

  alias Telixir.Client.History.ById
  alias Telixir.Client.Messages

  @doc "See `Telixir.callback_message/2`."
  @spec message(Telixir.Callback.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def message(%Telixir.Callback{client: client, message_id: id} = callback, opts \\ []) do
    case ById.get_messages(client, callback, [id], opts) do
      {:ok, [%Telixir.Message{} = message]} -> {:ok, message}
      {:ok, [nil]} -> {:error, Telixir.Error.new(:message_not_found, "the message was deleted")}
      {:error, error} -> {:error, error}
    end
  end

  @doc "See `Telixir.reply/3`: sends to the chat of the message whose button was pressed."
  @spec reply(Telixir.Callback.t(), String.t() | Telixir.Text.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def reply(%Telixir.Callback{client: client} = callback, text, opts),
    do: Messages.send_message(client, callback, text, opts)
end
