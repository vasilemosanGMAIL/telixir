defmodule Telixir.Client.Album do
  @moduledoc """
  The function behind `Telixir.send_album/4`, in the caller's process. An album goes out in two
  steps, as Telegram needs: each file is uploaded and registered with `messages.uploadMedia`
  (which stores it as a photo or document), then all of them in one
  `messages.sendMultiMedia`, so they arrive grouped. Each item carries its random id across
  retries, so a retry never sends it twice.
  """

  alias Telixir.Client.MediaItem
  alias Telixir.Client.MediaOptions
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.SendRequest
  alias Telixir.Client.SentMessage

  @doc "Sends `files` (2 to 10) as one album; the caption goes on the first."
  @spec send_album(term(), Telixir.Peer.t(), [MediaItem.item()], keyword()) ::
          {:ok, [Telixir.Message.t()]} | {:error, Telixir.Error.t()}
  def send_album(client, peer, files, opts) when is_list(files) do
    opts = MediaOptions.validate_album!(opts)
    check_count!(files)

    deadline = MediaOptions.deadline(opts)

    with {:ok, caption, entities} <- MediaOptions.caption(client, opts),
         {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         {:ok, media} <- MediaItem.register_all(client, input, files, opts, deadline) do
      send_opts = MediaOptions.send_opts(opts, [])
      request = SendRequest.album(input, media, {caption, entities}, send_opts)
      send(client, request, deadline)
    end
  end

  defp check_count!(files) do
    count = length(files)

    unless count in 2..10,
      do: raise(ArgumentError, "an album has 2 to 10 files, got #{count}")
  end

  defp send(client, request, deadline) do
    with {:ok, answer} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      SentMessage.all_from_answer(client, answer, request)
    end
  end
end
