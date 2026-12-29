defmodule Telixir.Test.Actions do
  # Each helper works on a live chat and on a Telixir.Test.Fake one (`fake:` in
  # Telixir.Test.Case):
  # the count is the two backends, and splitting by backend would split the public module.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  What a `Telixir.Test.Case` test sends in its chat, imported in its tests: text, photos and
  files (buttons are `Telixir.Test.Buttons`). Each is paced and recorded in the transcript, and a
  failure fails the test with the conversation so far.

      send!(chat, "/create")
      send_photos!(chat, ["test/fixtures/living_room.jpg"])
  """

  alias Telixir.Client.MediaOptions
  alias Telixir.Client.SendRequest
  alias Telixir.Test.Chat
  alias Telixir.Test.Fake

  @doc """
  Sends `text` (a string or `Telixir.Text`); takes the options of `Telixir.send_message/4`. On a fake
  (`Telixir.Test.Case`'s `:fake`), the test's user sends it to the bot, with `:reply_to` only.
  """
  @spec send!(Chat.t(), String.t() | Telixir.Text.t(), keyword()) :: Telixir.Message.t()
  def send!(chat, text, opts \\ [])

  def send!(%Chat{fake: {fake, user}} = chat, text, opts) do
    :ok = Chat.record(chat, {:sent, to_string(text)})
    request_opts = Chat.request_options(chat, opts)
    opts = SendRequest.validate!(request_opts)

    message =
      Fake.deliver(fake, user, to_string(text), Keyword.take(opts, [:reply_to]))

    :ok = Chat.track(chat, [message])
    message
  end

  def send!(%Chat{} = chat, text, opts) do
    :ok = Chat.pace(chat)
    request_opts = Chat.request_options(chat, opts)
    result = Telixir.Conversation.send_message(chat.conversation, text, request_opts)
    :ok = Chat.record(chat, {:sent, to_string(text)})

    case result do
      {:ok, message} ->
        :ok = Chat.track(chat, [message])
        message

      {:error, error} ->
        Chat.fail!(chat, "sending a message failed: #{Exception.message(error)}")
    end
  end

  @doc """
  Edits a message previously sent by this test (or its media caption). Uses the caller's
  current `Telixir.Test.Chat`, the options of `Telixir.edit_message/3`, shared pacing and inherited
  request timeout. A per-call `:timeout` wins. Records the attempted edit and fails with
  the transcript on error. Another client/chat or a bot's reply cannot be edited.
  Send helpers register messages automatically; adopt direct `Telixir` sends explicitly with
  `Telixir.Test.Chat.track/2` first (which also opts them into cleanup).

      sent = send!(chat, "Price: 500 EUR")
      edit!(sent, "Price: 600 EUR")

  On a fake, sends the user's edit to the bot's `handle_edit/2` handler. `assert_edit/3`
  instead waits for an edit made by the bot.
  """
  @spec edit!(Telixir.Message.t(), String.t() | Telixir.Text.t() | nil, keyword()) ::
          Telixir.Message.t()
  defdelegate edit!(message, text, opts \\ []), to: Telixir.Test.Edits

  @doc """
  Sends photos: one as a photo, several as an album (the caption goes on the first). Takes
  the options of `Telixir.send_photo/4`. Returns the messages sent.
  """
  @spec send_photos!(Chat.t(), [Telixir.file()], keyword()) :: [Telixir.Message.t()]
  def send_photos!(%Chat{} = chat, files, opts \\ []) when is_list(files),
    do: send_media!(chat, :photo, files, opts)

  @doc """
  Sends files as documents: one alone, several as an album. Takes the options of
  `Telixir.send_document/4`. Returns the messages sent.
  """
  @spec send_files!(Chat.t(), [Telixir.file()], keyword()) :: [Telixir.Message.t()]
  def send_files!(%Chat{} = chat, files, opts \\ []) when is_list(files),
    do: send_media!(chat, :document, files, opts)

  defp send_media!(%Chat{fake: {fake, user}} = chat, kind, files, opts) do
    request_opts = Chat.request_options(chat, opts)
    opts = validate_media!(kind, files, request_opts)
    count = length(files)
    :ok = Chat.record(chat, {:sent, "(#{count} #{kind}#{if count > 1, do: "s"})"})

    contents = for file <- files, do: fake_content(kind, file)
    messages = fake_media(fake, user, contents, caption: opts[:caption])
    :ok = Chat.track(chat, messages)
    messages
  end

  defp send_media!(chat, kind, files, opts) do
    :ok = Chat.pace(chat)
    request_opts = Chat.request_options(chat, opts)
    result = send_media(chat.conversation, kind, files, request_opts)
    count = length(files)
    :ok = Chat.record(chat, {:sent, "(#{count} #{kind}#{if count > 1, do: "s"})"})
    sent = ok!(chat, result, "sending #{kind}s")
    messages = List.wrap(sent)
    :ok = Chat.track(chat, messages)
    messages
  end

  defp fake_media(fake, user, [content], opts), do: [Fake.deliver(fake, user, content, opts)]
  defp fake_media(fake, user, album, opts), do: Fake.deliver_album(fake, user, album, opts)

  # The options the live call would check, so a test that runs on a fake fails the same way.
  defp validate_media!(kind, [_file], opts), do: MediaOptions.validate!(opts, kind)
  defp validate_media!(_kind, _files, opts), do: MediaOptions.validate_album!(opts)

  defp send_media(conversation, :photo, [file], opts),
    do: Telixir.Conversation.send_photo(conversation, file, opts)

  defp send_media(conversation, :document, [file], opts),
    do: Telixir.Conversation.send_document(conversation, file, opts)

  defp send_media(conversation, :photo, files, opts),
    do: Telixir.Conversation.send_album(conversation, files, opts)

  defp send_media(conversation, :document, files, opts) do
    documents = for file <- files, do: {:document, file}
    Telixir.Conversation.send_album(conversation, documents, opts)
  end

  defp fake_content(:photo, _file), do: :photo
  defp fake_content(:document, {:binary, _data, name}), do: {:document, name}
  defp fake_content(:document, path), do: {:document, Path.basename(path)}

  defp ok!(_chat, {:ok, value}, _what), do: value

  defp ok!(chat, {:error, error}, what),
    do: Chat.fail!(chat, "#{what} failed: #{Exception.message(error)}")
end
