defmodule Telixir.Client.Media do
  @moduledoc """
  The function behind `Telixir.send_photo/4`, `Telixir.send_document/4`, `Telixir.send_video/4`,
  `Telixir.send_voice/4` and `Telixir.send_audio/4` (albums are
  `Telixir.Client.Album`). It runs in the caller's process: the file is uploaded
  (`Telixir.Client.Upload`), the caption formatted, and the answer becomes a `Telixir.Message` here.
  The request carries one random id across retries, so a retry never sends it twice.
  """

  alias Telixir.Client.MediaItem
  alias Telixir.Client.MediaOptions
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.SendRequest
  alias Telixir.Client.SentMessage

  @doc "Sends `file` as `kind`: a photo, a document, a video, a voice note or an audio file."
  @spec send_media(term(), Telixir.Peer.t(), MediaItem.kind(), MediaItem.file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_media(client, peer, kind, file, opts) do
    opts = MediaOptions.validate!(opts, kind)
    deadline = MediaOptions.deadline(opts)

    with {:ok, caption, entities} <- MediaOptions.caption(client, opts),
         {:ok, {input, chat_id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         {:ok, media} <- MediaItem.upload(client, {kind, file}, opts, deadline) do
      send_opts = MediaOptions.send_opts(opts, entities)
      request = SendRequest.media(input, media, caption, send_opts)
      send(client, request, chat_id, deadline)
    end
  end

  defp send(client, request, chat_id, deadline) do
    with {:ok, answer} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      SentMessage.from_answer(client, answer, request, chat_id)
    end
  end
end
