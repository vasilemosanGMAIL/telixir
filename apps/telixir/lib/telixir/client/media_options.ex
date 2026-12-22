defmodule Telixir.Client.MediaOptions do
  @moduledoc """
  The options of `Telixir.send_photo/4` and the other media sends, and of `Telixir.send_album/4`:
  checked against what the kind of file takes (a document has no `:spoiler`, a photo no
  `:file_name`), the caption formatted (`Telixir.Client.InputText`), and the deadline of the whole
  call (5 minutes by default: uploads take longer than a message).
  """

  alias Telixir.Client.InputText
  alias Telixir.Client.Requests
  alias Telixir.Client.SendRequest

  @default_timeout 300_000
  @common [:caption, :parse_mode, :entities, :reply_to, :silent, :schedule, :progress] ++
            [:timeout, :buttons, :keyboard]
  @file_options [:mime_type, :file_name]
  @video_options [:duration, :width, :height, :supports_streaming]

  # What each kind of file takes, besides @common; an album item takes these alone.
  @kind_options %{
    photo: [:spoiler],
    document: @file_options,
    video: [:spoiler | @file_options] ++ @video_options,
    voice: [:duration | @file_options],
    audio: [:duration, :title, :performer | @file_options]
  }

  # Set on each album item instead, as they differ from file to file.
  @per_item @file_options ++ @video_options

  @doc """
  Checks `opts` for a file of `kind`; an unknown option, or one the kind doesn't take (a
  document's `:spoiler`), raises `ArgumentError`.
  """
  @spec validate!(keyword(), Telixir.Client.MediaItem.kind()) :: keyword()
  def validate!(opts, kind) do
    allowed = Map.fetch!(@kind_options, kind)
    Keyword.validate!(opts, @common ++ allowed)
  end

  @doc """
  Like `validate!/2`, for an album: no buttons (Telegram doesn't put them under albums), and
  `:spoiler` for every photo and video. What differs between files (`:file_name`,
  `:duration`, ...) is set on the item: `{:video, file, duration: 42}` (`validate_item!/2`).
  """
  @spec validate_album!(keyword()) :: keyword()
  def validate_album!(opts) do
    if Keyword.has_key?(opts, :buttons) or Keyword.has_key?(opts, :keyboard),
      do: raise(ArgumentError, "an album can't have :buttons: Telegram doesn't allow them")

    case Enum.find(@per_item, &Keyword.has_key?(opts, &1)) do
      nil -> Keyword.validate!(opts, [:spoiler | @common])
      key -> raise ArgumentError, per_item_message(key)
    end
  end

  defp per_item_message(key) do
    "#{inspect(key)} is set on each album item, not on the album: " <>
      "{:video, file, [#{key}: ...]}"
  end

  @doc "Checks the options of one album item of `kind` (`:photo`, `:video` or `:document`)."
  @spec validate_item!(Telixir.Client.MediaItem.kind(), keyword()) :: keyword()
  def validate_item!(kind, opts) do
    allowed = Map.fetch!(@kind_options, kind)
    Keyword.validate!(opts, allowed)
  end

  @doc "The caption's text and TL entities (`:caption`, `:parse_mode`, `:entities`)."
  @spec caption(term(), keyword()) :: {:ok, String.t(), [map()]} | {:error, Telixir.Error.t()}
  def caption(client, opts) do
    text = Keyword.get(opts, :caption, "")
    formatting = Keyword.take(opts, [:parse_mode, :entities])
    InputText.build(client, text, formatting)
  end

  @doc "The options a send request takes (`Telixir.Client.SendRequest`), with the caption's entities."
  @spec send_opts(keyword(), [map()]) :: keyword()
  def send_opts(opts, entities) do
    common = Keyword.take(opts, [:reply_to, :silent, :schedule, :buttons, :keyboard])
    SendRequest.with_entities(common, entities)
  end

  @doc "The deadline of the whole call (`:timeout`)."
  @spec deadline(keyword()) :: integer() | :infinity
  def deadline(opts) do
    timeout = opts[:timeout] || @default_timeout
    Requests.deadline(timeout)
  end
end
