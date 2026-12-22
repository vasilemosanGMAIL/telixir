defmodule Telixir.Client.Download do
  @moduledoc """
  Downloads a photo or document (`Telixir.download/2`, `Telixir.download_media/3`) in the caller's
  process, from the DC that stores it (`Telixir.Client.DcSession`).

  `Telixir.Client.Download.Source` says what to fetch and from where, `Telixir.Client.Download.Parts`
  fetches it as a lazy stream of 512 KB parts, and `Telixir.Client.Download.Sink` delivers them: to
  a file, as one binary, or as the stream.

  A file Telegram serves from a CDN DC comes from there, decrypted and checked against the
  file DC's hashes (`Telixir.Client.Download.Cdn`).
  """

  alias Telixir.Client.Download.Sink
  alias Telixir.Client.Download.Source

  @max_size 100 * 1024 * 1024
  @options [
    to: :binary,
    progress: nil,
    parallel: 4,
    timeout: :infinity,
    size: nil,
    max_size: @max_size
  ]

  @typedoc "What can be downloaded."
  @type media :: Telixir.Photo.t() | Telixir.Document.t()

  @typedoc "What a download gives: the path, the bytes, or the stream of parts."
  @type result :: {:ok, binary() | Enumerable.t()} | {:error, Telixir.Error.t()}

  @doc "Downloads the photo or document of `message` (see `Telixir.download/2`)."
  @spec download(Telixir.Message.t(), keyword()) :: result()
  def download(%Telixir.Message{media: media, client: client} = message, opts),
    do: start(client, media, message, opts)

  @doc "Downloads `media` for `client` (see `Telixir.download_media/3`)."
  @spec download(term(), media(), keyword()) :: result()
  def download(client, media, opts), do: start(client, media, nil, opts)

  defp start(_client, nil, _message, _opts),
    do: {:error, Telixir.Error.new(:file_invalid, "the message has no photo or document")}

  defp start(client, media, message, opts) do
    opts = Keyword.validate!(opts, @options)
    :ok = Enum.each(opts, &check!/1)

    with {:ok, source} <- Source.of(media, opts[:size]) do
      job = %{
        client: client,
        message: message,
        source: source,
        timeout: opts[:timeout],
        parallel: opts[:parallel],
        progress: opts[:progress],
        max_size: opts[:max_size]
      }

      Sink.deliver(job, opts[:to])
    end
  end

  # Values are shown: none of these options holds a secret.
  defp check!({:to, to}) when is_binary(to) or to in [:binary, :stream], do: :ok
  defp check!({:progress, progress}) when is_nil(progress) or is_function(progress, 2), do: :ok
  defp check!({:parallel, n}) when is_integer(n) and n in 1..16, do: :ok
  defp check!({:timeout, t}) when t == :infinity or (is_integer(t) and t > 0), do: :ok
  defp check!({:size, size}) when is_nil(size) or is_binary(size), do: :ok
  defp check!({:max_size, max}) when is_integer(max) and max > 0, do: :ok

  defp check!({name, value}) do
    expected = %{
      to: "a path, :binary or :stream",
      progress: "nil or a function of 2 arguments",
      parallel: "an integer from 1 to 16",
      timeout: ":infinity or a positive integer (ms)",
      size: "nil or a photo size type such as \"y\"",
      max_size: "a positive integer (bytes)"
    }

    raise ArgumentError, "#{name}: must be #{expected[name]}, got: #{inspect(value)}"
  end
end
