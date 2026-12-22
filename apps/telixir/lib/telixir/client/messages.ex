defmodule Telixir.Client.Messages do
  @moduledoc """
  The functions behind `Telixir.send_message/4` and `Telixir.reply/3`. They run in the caller's
  process: the text is formatted (`Telixir.Client.InputText`), the peer resolves from the cache
  (`Telixir.Client.Resolver`), and the answer becomes a `Telixir.Message` here
  (`Telixir.Client.SentMessage`), not in the client or the engine.

  A sent message gets a random id once, before the first attempt (`Telixir.Client.SendRequest`).
  `Telixir.Client.Requests` sends the same request on every retry, so Telegram drops a repeat
  instead of posting it twice.
  """

  alias Telixir.Client.InputText
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.SendRequest
  alias Telixir.Client.SentMessage

  @default_timeout 30_000

  @doc "See `Telixir.send_message/4`."
  @spec send_message(term(), Telixir.Peer.t(), String.t() | Telixir.Text.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_message(client, peer, text, opts \\ [])
      when (is_binary(text) or is_struct(text, Telixir.Text)) and is_list(opts) do
    opts = SendRequest.validate!(opts)
    deadline = deadline(opts)

    with {:ok, string, entities} <- InputText.build(client, text, opts),
         {:ok, {input, chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         request = request(input, string, entities, opts),
         {:ok, answer} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      SentMessage.from_answer(client, answer, request, chat_id)
    end
  end

  defp deadline(opts) do
    timeout = opts[:timeout] || @default_timeout
    Requests.deadline(timeout)
  end

  defp request(input, string, entities, opts) do
    opts = SendRequest.with_entities(opts, entities)
    SendRequest.new(input, string, opts)
  end

  @doc "See `Telixir.reply/3`."
  @spec reply(Telixir.Message.t(), String.t() | Telixir.Text.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def reply(%Telixir.Message{client: client, id: id} = message, text, opts \\ []),
    do: send_message(client, message, text, with_reply_to(opts, id))

  defp with_reply_to(opts, id), do: if(opts[:reply_to], do: opts, else: [{:reply_to, id} | opts])
end
