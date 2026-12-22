defmodule Telixir.Client.Forward do
  @moduledoc """
  The function behind `Telixir.forward_messages/4`, in the caller's process: messages of one chat
  forwarded to another (`messages.forwardMessages`), 100 per request, each with a random id
  kept across retries, so a retry never forwards twice. The new messages are found in
  Telegram's answer by those ids (`Telixir.Client.SentMessage`); `nil` for one Telegram skipped.
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.SendRequest
  alias Telixir.Client.SentMessage

  @chunk 100
  @options [
    from: nil,
    silent: false,
    drop_author: false,
    drop_captions: false,
    schedule: nil,
    timeout: 30_000
  ]

  @doc "See `Telixir.forward_messages/4`."
  @spec forward_messages(
          term(),
          Telixir.Peer.t(),
          [Telixir.Message.t() | pos_integer()],
          keyword()
        ) ::
          {:ok, [Telixir.Message.t() | nil]} | {:error, Telixir.Error.t()}
  def forward_messages(client, to, messages, opts) do
    opts = Keyword.validate!(opts, @options)
    drop_captions = opts[:drop_captions] == true
    {from, ids} = source!(messages, opts[:from])
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, {to_input, _to_id}} <- Resolver.resolve(client, to, Requests.left(deadline)),
         {:ok, {from_input, _from_id}} <- Resolver.resolve(client, from, Requests.left(deadline)) do
      # Telegram drops captions only from copies without their author, as the apps do.
      flags =
        SendRequest.schedule(
          %{
            silent: opts[:silent] == true,
            drop_author: opts[:drop_author] == true or drop_captions,
            drop_media_captions: drop_captions
          },
          {:schedule, opts[:schedule]}
        )

      job = %{client: client, from: from_input, to: to_input, flags: flags, deadline: deadline}
      chunks = Enum.chunk_every(ids, @chunk)
      forward_all(job, chunks)
    end
  end

  # One source chat: Telixir.Message structs carry theirs, ids need `from:`.
  defp source!([], _from), do: raise(ArgumentError, "nothing to forward: the list is empty")

  defp source!([%Telixir.Message{} | _more] = messages, from) do
    chats =
      messages
      |> Enum.map(&chat_of/1)
      |> Enum.uniq_by(&chat_id/1)

    case chats do
      [chat] when from == nil -> {chat, Enum.map(messages, &message_id!/1)}
      [_chat] -> raise ArgumentError, "from: is for ids; Telixir.Message structs carry their chat"
      _many -> raise ArgumentError, "forward messages of one chat at a time"
    end
  end

  defp source!(ids, nil) when is_list(ids),
    do: raise(ArgumentError, "forwarding message ids needs from: (the chat they're in)")

  defp source!(ids, from) when is_list(ids), do: {from, Enum.map(ids, &message_id!/1)}

  defp chat_of(%Telixir.Message{chat: %{} = chat}), do: chat
  defp chat_of(%Telixir.Message{chat_id: chat_id}), do: chat_id

  defp chat_of(_other),
    do: raise(ArgumentError, "expected Telixir.Message structs of one chat, or ids with from:")

  defp chat_id(%{id: id}), do: id
  defp chat_id(id), do: id

  defp message_id!(%Telixir.Message{id: id}), do: id
  defp message_id!(id) when is_integer(id) and id in 1..2_147_483_647, do: id

  defp message_id!(_other),
    do:
      raise(ArgumentError, "expected Telixir.Message structs or message ids (positive integers)")

  # Chunks forwarded before one that fails stay forwarded (documented in Telixir).
  defp forward_all(job, chunks) do
    result =
      Enum.reduce_while(chunks, {:ok, []}, fn ids, {:ok, done} ->
        case forward(job, ids) do
          {:ok, messages} -> {:cont, {:ok, [messages | done]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    with {:ok, done} <- result do
      in_order = :lists.reverse(done)
      {:ok, Enum.concat(in_order)}
    end
  end

  defp forward(job, ids) do
    random_ids = for _id <- ids, do: random_id()

    request =
      Enum.into(job.flags, %{
        _: :"messages.forwardMessages",
        from_peer: job.from,
        id: ids,
        random_id: random_ids,
        to_peer: job.to
      })

    with {:ok, answer} <-
           Requests.invoke(job.client, request, timeout: Requests.left(job.deadline)) do
      SentMessage.by_random_ids(job.client, answer, random_ids, request._)
    end
  end

  defp random_id do
    <<id::signed-64>> = :crypto.strong_rand_bytes(8)
    id
  end
end
