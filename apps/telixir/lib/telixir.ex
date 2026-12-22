defmodule Telixir do
  # The facade delegates to every area (accounts, login, requests, messages, chats, updates)
  # and names their types: its dependencies are the API's breadth, not coupling.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  A Telegram client for user accounts and bots, over native MTProto.

  Each account is a process under your supervision tree; its `:name` is the `client` argument
  of every function:

      children = [
        {Telixir,
         name: :agent_42,
         api_id: 12345,
         api_hash: System.fetch_env!("TG_API_HASH"),
         storage: {Telixir.Storage.File, path: "agent_42.session", key: session_key}}
      ]

  Log in by QR code, scanned in a Telegram app where the user is already logged in. That's
  the recommended way: Telegram often doesn't deliver login codes to third-party apps (see
  `Telixir.Auth`).

      {:ok, user} =
        Telixir.qr_login(:agent_42,
          qr: fn %Telixir.Auth.QrCode{url: url} -> MyApp.show_qr(url) end,
          password: fn hint -> MyApp.ask_password(hint) end
        )

  The storage keeps the auth key, so after a restart the client is logged in again without
  logging in. Several accounts: start several children with different names.

  Send messages to any form of peer (`Telixir.Peer`):

      {:ok, message} = Telixir.send_message(:agent_42, "@ana", "Viewing at 15:00?")
      {:ok, _reply} = Telixir.reply(message, "Confirmed")

  Format them with `Telixir.Text` (a string is always plain text):

      import Telixir.Text, only: :sigils
      Telixir.send_message(:agent_42, "@ana", ~m"Hi **#{name}**, the viewing is at #{time}")

  Handle incoming messages with a module that uses `Telixir.Handler`, or receive raw updates with
  `subscribe/1`. Wait for answers in a chat, step by step, with `conversation/4`.

  Every function returns `{:ok, value}` or `{:error, %Telixir.Error{}}`; most have a `!`
  variant that returns the value or raises `Telixir.Error`, for scripts.

  ## Options

  For `{Telixir, options}` in a supervision tree, or `start_link/1`. A missing, unknown or bad one
  raises `ArgumentError`, naming the option but never its value. The client's state never
  shows the API hash, the bot token or the storage options in `inspect/1`, so supervisor and
  crash reports don't either.

  | Option | Default | |
  |---|---|---|
  | `:name` | required | any term; the `client` argument of every `Telixir` function |
  | `:api_id`, `:api_hash` | required | from my.telegram.org (`api_hash` is a secret) |
  | `:storage` | `{Telixir.Storage.Memory, []}` | `{module, opts}`, see `Telixir.Storage` |
  | `:bot_token` | `nil` | a bot's token from @BotFather (a secret): the client logs in as that bot by itself, retrying network and server failures, and logs an error if the token is wrong or the stored session is another account's (`Telixir.login/2` then returns that error) |
  | `:test` | `false` | use Telegram's test DCs |
  | `:dc` | DC 2 | `{dc_id, ip_tuple, port}` to connect to first |
  | `:device_model` | `"Elixir"` | `initConnection`; shown in the account's Devices list |
  | `:system_version` | `"OTP"` | `initConnection`; shown in the Devices list |
  | `:app_version` | `"0.1.0"` | `initConnection`; shown in the Devices list |
  | `:lang_code` | `"en"` | the app's language (`initConnection`) |
  | `:system_lang_code` | `"en-US"` | the system locale, language and region (`initConnection`) |
  | `:flood_sleep_threshold` | `60` | `FLOOD_WAIT`s up to this many seconds are slept through |
  | `:server_error_backoff` | `1000` | ms before retrying after a Telegram server error (500, `-503`); doubles each retry |
  | `:max_pending` | `1024` | maximum waiting callers and session requests |
  | `:keepalive` | `60000` | ms between keepalive pings on each connection, 1000 to 70000. A connection that hears nothing for two intervals is made again: lower it on networks that drop idle connections sooner |
  | `:proxy` | `nil` | `{:socks5, host, port}`, `{:socks5, host, port, username: ..., password: ...}` or `{:mtproxy, host, port, secret}` (the secret as in the proxy's link: hex or base64, with its `dd` or `ee` prefix if it has one; `ee` is fake-TLS) |
  | `:obfuscated` | `false` | obfuscate the connection (for networks that block MTProto); an MTProxy always is |
  | `:owner` | `nil` | a pid that receives `{:tg, name, event}` (`:logged_out`, ...) |
  | `:rsa_keys` | Telegram's | server keys (tests only) |
  """

  alias Telixir.Client.Account
  alias Telixir.Client.Album
  alias Telixir.Client.BotCommands
  alias Telixir.Client.CallbackMessage
  alias Telixir.Client.Callbacks
  alias Telixir.Client.Chats
  alias Telixir.Client.ChatSearch
  alias Telixir.Client.Click
  alias Telixir.Client.Config
  alias Telixir.Client.Contacts
  alias Telixir.Client.Conversation.Runner
  alias Telixir.Client.Delete
  alias Telixir.Client.Dialogs
  alias Telixir.Client.Download
  alias Telixir.Client.Edit
  alias Telixir.Client.Forward
  alias Telixir.Client.FullInfo
  alias Telixir.Client.History
  alias Telixir.Client.InviteLinks
  alias Telixir.Client.Media
  alias Telixir.Client.Members
  alias Telixir.Client.Members.Listing
  alias Telixir.Client.Members.Lookup
  alias Telixir.Client.Membership
  alias Telixir.Client.MessageActions
  alias Telixir.Client.MessageRef
  alias Telixir.Client.Messages
  alias Telixir.Client.Profile
  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver
  alias Telixir.Client.Search
  alias Telixir.Client.Subscribers
  alias Telixir.Client.Typing
  alias Telixir.Conversation
  alias Telixir.TL.Check

  @typedoc """
  A client: the `:name` it was started with (an atom, or any term such as
  `{:agent, 42}`), or its pid.
  """
  @type client :: term()

  @typedoc """
  A file to send:

    * a path, streamed from disk
    * `{:binary, data, file_name}` - bytes in memory
    * `{:stream, enumerable, file_name, size}` - chunks of any size from a stream (S3, an
      HTTP download), `size` bytes in all
    * a `Telixir.Photo` or `Telixir.Document` from a received message, or the `Telixir.Message` - sent
      again by its id, with nothing uploaded
  """
  @type file ::
          Path.t()
          | {:binary, binary(), String.t()}
          | {:stream, Enumerable.t(), String.t(), non_neg_integer()}
          | Telixir.Photo.t()
          | Telixir.Document.t()
          | Telixir.Message.t()

  @typedoc """
  An album item: a file (sent as a photo; one already on Telegram as what it is), or one
  tagged `:photo`, `:video` or `:document`, with options of its own or not:
  `{:document, "plan.pdf", file_name: "Floor plan.pdf"}`, `{:video, file, duration: 42}`.
  """
  @type album_item ::
          file()
          | {:photo | :video | :document, file()}
          | {:photo | :video | :document, file(), keyword()}

  @typedoc "A button under a message: its label, `{row, column}`, or the `Telixir.Button`."
  @type button :: String.t() | {non_neg_integer(), non_neg_integer()} | Telixir.Button.t()

  @typedoc "Messages to delete: `Telixir.Message`s, or their ids."
  @type message_ids :: [integer() | Telixir.Message.t()]

  @typedoc "Reactions for `react/3`: an emoji, `{:custom, document_id}`, a list, or `nil`."
  @type reactions :: String.t() | {:custom, integer()} | [String.t() | {:custom, integer()}] | nil

  @typedoc "What a download gives: the bytes, a stream of chunks, or the path written."
  @type download_result ::
          {:ok, binary() | Enumerable.t() | Path.t()} | {:error, Telixir.Error.t()}

  @doc """
  A child spec: `{Telixir, options}` in a supervision tree. See "Options" above.

  The options are checked here: a missing, unknown or bad one raises `ArgumentError` when the
  supervisor starts, naming the option but never its value. And
  the start call holds the checked config, so supervisor reports never show the API hash or
  storage key.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    config = Config.new!(opts)
    %{id: {__MODULE__, config.name}, start: {Account, :start_link, [config]}, type: :supervisor}
  end

  @doc """
  Starts a client (and its updates engine) linked to the caller. See "Options" above.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    config = Config.new!(opts)
    Account.start_link(config)
  end

  @doc """
  Sends a raw API request (a `Telixir.TL.Api` object) and returns the raw result.

  Handled for you, at most twice per call and within its `:timeout`:

    * `FLOOD_WAIT_X` and `FLOOD_PREMIUM_WAIT_X` up to the client's `:flood_sleep_threshold`
      are slept through, then retried
    * Telegram's transient server errors (`Telixir.Error.server_error?/1`) are retried after the
      client's `:server_error_backoff` (1 s, then 2 s)
    * `PHONE_`, `USER_` and `NETWORK_MIGRATE_X` move the client to DC X, then retry
    * errors that mean the account was logged out are reported to the client

  Anything else comes back as `{:error, %Telixir.Error{}}`: a bad request or a missing right fails
  the same way when sent again.

  The request is checked against the schema before it's sent (`Telixir.TL.Check`): an unknown name, a
  missing required field, or a field the method doesn't have (`limt:`, say: "did you mean
  :limit?"), at any depth, raises `ArgumentError`. A peer goes in as its `InputPeer`, from
  `input_peer/3`.

  Options: `:timeout` (ms, default 30 s).

      {:ok, %{_: :config}} = Telixir.invoke(:agent_42, %{_: :"help.getConfig"})
  """
  @spec invoke(client(), Telixir.TL.Api.object(), keyword()) ::
          {:ok, term()} | {:error, Telixir.Error.t()}
  def invoke(client, request, opts \\ []) do
    :ok = checked!(request)
    Requests.invoke(client, request, opts)
  end

  @doc "Like `invoke/3`, but returns the result or raises `Telixir.Error`."
  @spec invoke!(client(), Telixir.TL.Api.object(), keyword()) :: term()
  def invoke!(client, request, opts \\ []), do: ok!(invoke(client, request, opts))

  @doc ~S"""
  The `InputPeer` that raw requests (`invoke/3`) take for `peer`, any form of `Telixir.Peer`:

      {:ok, peer} = Telixir.input_peer(:agent_42, "@ana")
      Telixir.invoke(:agent_42, %{_: :"messages.getPeerSettings", peer: peer})

  From the peer cache when it knows the peer; a username or phone it doesn't know is asked from
  Telegram. Options: `:timeout` (ms, default 30 s).
  """
  @spec input_peer(client(), Telixir.Peer.t(), keyword()) ::
          {:ok, map()} | {:error, Telixir.Error.t()}
  def input_peer(client, peer, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: 30_000)

    with {:ok, {input, _chat_id}} <- Resolver.resolve(client, peer, opts[:timeout]),
         do: {:ok, input}
  end

  @doc "Like `input_peer/3`, but returns the `InputPeer` or raises `Telixir.Error`."
  @spec input_peer!(client(), Telixir.Peer.t(), keyword()) :: map()
  def input_peer!(client, peer, opts \\ []), do: ok!(input_peer(client, peer, opts))

  @doc ~S"""
  The message `id` of the chat `peer` (any form of `Telixir.Peer`), for one known only by its
  chat and id, such as one an app stored. It's a `Telixir.Message` with only its client, chat and
  id, and every function that acts on a message takes it:

      {:ok, message} = Telixir.message(:agent_42, "@ana", 120)
      {:ok, _edited} = Telixir.edit_message(message, "Moved to 16:00")
      :ok = Telixir.pin_message(message)

  The message isn't fetched: only `peer` is found, from the peer cache, or once from Telegram
  for a username or phone it doesn't know. To read its text, buttons or media (for `click/3`
  or `download/2`), fetch it with `get_messages/4`. Options: `:timeout` (ms, default 30 s).
  An id that isn't a positive integer raises `ArgumentError`.
  """
  @spec message(client(), Telixir.Peer.t(), pos_integer(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def message(client, peer, id, opts \\ []) do
    opts = Keyword.validate!(opts, timeout: 30_000)
    MessageRef.with(client, {peer, id}, opts, &{:ok, &1})
  end

  @doc "Like `message/4`, but returns the message or raises `Telixir.Error`."
  @spec message!(client(), Telixir.Peer.t(), pos_integer(), keyword()) :: Telixir.Message.t()
  def message!(client, peer, id, opts \\ []), do: ok!(message(client, peer, id, opts))

  @doc ~S"""
  Sends a text message to `peer`, which can be `"me"`, `"@username"`, a `t.me` link,
  `"+phone"`, an id, or a `Telixir.User`, `Telixir.Chat` or `Telixir.Message` (see `Telixir.Peer`):

      {:ok, %Telixir.Message{id: id}} = Telixir.send_message(:agent_42, "@ana", "Viewing at 15:00?")
      {:ok, _message} = Telixir.send_message(:agent_42, "+999 66 1 2345", "Hi", silent: true)

  `text` is a string, sent as plain text, or a `Telixir.Text` with its formatting:

      import Telixir.Text, only: :sigils
      Telixir.send_message(:agent_42, "@ana", ~m"**#{count}** homes match, see #{link}")
      Telixir.send_message(:agent_42, "@ana", template, parse_mode: :markdown)

  Options:

    * `:parse_mode` - `:markdown` or `:html` to parse a string (see `Telixir.Text`); bad markup
      returns `{:error, %Telixir.Error{type: :invalid_markup}}`. Never for text from users: use
      the `Telixir.Text` sigils or builders, which insert it as plain text
    * `:reply_to` - a message id or `Telixir.Message` in the same chat to reply to
    * `:silent` - send without a notification sound (default `false`)
    * `:schedule` - a `DateTime` to send it at instead of now; the message returned is the
      scheduled one
    * `:link_preview` - show a preview of the first link (default `true`)
    * `:entities` - formatting for a string, as `Telixir.Entity` structs or TL `MessageEntity`
      maps (offsets in UTF-16 code units)
    * `:buttons` - buttons under the message, by row (see `Telixir.Button`): inline ones
      (`Telixir.Button.callback/2`, `url/2`, `copy/2`) or a reply keyboard (`Telixir.Button.text/1`,
      `request_phone/1`, `request_location/1`), not both. `:remove` hides the reply keyboard
      the chat shows; `:force_reply` opens a reply to this message
    * `:keyboard` - for a reply keyboard, `:force_reply` or `:remove`: `resize` (default
      `true`), `one_time` (hidden once pressed), `persistent`, `placeholder` (the input
      field's hint), `selective`
    * `:timeout` - ms for the whole call, finding the peer included (default 30 s)

  With buttons:

      Telixir.send_message(:bot, chat, "Which type?",
        buttons: [[Telixir.Button.callback("House", "type:house"), Telixir.Button.url("Site", url)]]
      )

      Telixir.send_message(:bot, chat, "Your phone?",
        buttons: [[Telixir.Button.request_phone("Share my phone")]],
        keyboard: [one_time: true]
      )

  A mention of a user without a username (`Telixir.Text.mention/2`) needs the user in the peer
  cache, as a peer does. Retries never send the message twice: it carries one random id, and
  Telegram drops a repeat. An unknown option raises `ArgumentError`.
  """
  @spec send_message(client(), Telixir.Peer.t(), String.t() | Telixir.Text.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  defdelegate send_message(client, peer, text, opts \\ []), to: Messages

  @doc "Like `send_message/4`, but returns the message or raises `Telixir.Error`."
  @spec send_message!(client(), Telixir.Peer.t(), String.t() | Telixir.Text.t(), keyword()) ::
          Telixir.Message.t()
  def send_message!(client, peer, text, opts \\ []),
    do: ok!(Messages.send_message(client, peer, text, opts))

  @doc ~S"""
  Replies to `message` in its chat, from the client it came from. Takes the options of
  `send_message/4`.

      {:ok, _reply} = Telixir.reply(message, "Confirmed")

  Given a button press (`Telixir.Callback`), it sends to the chat of the message the button was
  under, without quoting it.
  """
  @spec reply(
          Telixir.Message.t() | Telixir.Callback.t(),
          String.t() | Telixir.Text.t(),
          keyword()
        ) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def reply(message_or_callback, text, opts \\ [])

  def reply(%Telixir.Callback{} = callback, text, opts),
    do: CallbackMessage.reply(callback, text, opts)

  def reply(message, text, opts), do: Messages.reply(message, text, opts)

  @doc "Like `reply/3`, but returns the message or raises `Telixir.Error`."
  @spec reply!(
          Telixir.Message.t() | Telixir.Callback.t(),
          String.t() | Telixir.Text.t(),
          keyword()
        ) ::
          Telixir.Message.t()
  def reply!(message, text, opts \\ []), do: ok!(reply(message, text, opts))

  @doc ~S"""
  Sends a photo to `peer`. `file` is a path, `{:binary, data, file_name}`,
  `{:stream, chunks, file_name, size}`, or a photo already on Telegram (`t:file/0`):

      {:ok, %Telixir.Message{media: %Telixir.Photo{}}} =
        Telixir.send_photo(:agent_42, "@ana", "photos/living_room.jpg", caption: "Living room")

      # Forward-free: send a received photo on, without downloading it
      {:ok, _copy} = Telixir.send_photo(:agent_42, "@bob", received_message)

  The file is uploaded in parallel 512 KB parts, streamed from disk. A photo is at most
  10 MB and any file at most 2,000 MB (Telegram's limits): a bigger one returns
  `{:error, %Telixir.Error{type: :file_invalid}}` before anything is sent. Options: those of
  `send_message/4` that fit (`:reply_to`, `:silent`, `:schedule`, `:timeout`, default
  5 minutes), plus:

    * `:caption` - a string or `Telixir.Text`, formatted like `send_message/4`'s text
      (`:parse_mode`, `:entities` apply to it)
    * `:buttons`, `:keyboard` - as in `send_message/4` (not for albums)
    * `:spoiler` - hide it until tapped
    * `:progress` - `fn sent_bytes, total_bytes -> ... end`, called after each part (for
      an album, the album's bytes so far against its total)
  """
  @spec send_photo(client(), Telixir.Peer.t(), file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_photo(client, peer, file, opts \\ []),
    do: Media.send_media(client, peer, :photo, file, opts)

  @doc "Like `send_photo/4`, but returns the message or raises `Telixir.Error`."
  @spec send_photo!(client(), Telixir.Peer.t(), file(), keyword()) :: Telixir.Message.t()
  def send_photo!(client, peer, file, opts \\ []), do: ok!(send_photo(client, peer, file, opts))

  @doc ~S"""
  Sends a file to `peer` as a document (kept as is: an image isn't compressed). `file` is a
  path, or `{:binary, data, file_name}`:

      {:ok, %Telixir.Message{media: %Telixir.Document{file_name: "contract.pdf"}}} =
        Telixir.send_document(:agent_42, "@ana", "contracts/contract.pdf")

  Takes the options of `send_photo/4` (but `:spoiler`), plus `:file_name` (default: the
  path's) and `:mime_type` (default: from the extension).
  """
  @spec send_document(client(), Telixir.Peer.t(), file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_document(client, peer, file, opts \\ []),
    do: Media.send_media(client, peer, :document, file, opts)

  @doc "Like `send_document/4`, but returns the message or raises `Telixir.Error`."
  @spec send_document!(client(), Telixir.Peer.t(), file(), keyword()) :: Telixir.Message.t()
  def send_document!(client, peer, file, opts \\ []),
    do: ok!(send_document(client, peer, file, opts))

  @doc ~S"""
  Sends a video that plays in the chat:

      {:ok, %Telixir.Message{media: %Telixir.Document{duration: 42.0}}} =
        Telixir.send_video(:agent_42, "@ana", "tours/oudegracht.mp4", duration: 42, width: 1280,
          height: 720, caption: "The tour")

  Takes the options of `send_document/4`, plus `:spoiler`, `:duration` (seconds),
  `:width`, `:height` and `:supports_streaming` (default `true`: it plays while it
  downloads). Telegram shows them before it has looked at the file itself.
  """
  @spec send_video(client(), Telixir.Peer.t(), file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_video(client, peer, file, opts \\ []),
    do: Media.send_media(client, peer, :video, file, opts)

  @doc "Like `send_video/4`, but returns the message or raises `Telixir.Error`."
  @spec send_video!(client(), Telixir.Peer.t(), file(), keyword()) :: Telixir.Message.t()
  def send_video!(client, peer, file, opts \\ []), do: ok!(send_video(client, peer, file, opts))

  @doc ~S"""
  Sends a voice note (OGG with Opus, as the apps record them):

      {:ok, _message} = Telixir.send_voice(:agent_42, "@ana", "notes/directions.ogg", duration: 12)

  Takes the options of `send_document/4`, plus `:duration` (seconds).
  """
  @spec send_voice(client(), Telixir.Peer.t(), file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_voice(client, peer, file, opts \\ []),
    do: Media.send_media(client, peer, :voice, file, opts)

  @doc "Like `send_voice/4`, but returns the message or raises `Telixir.Error`."
  @spec send_voice!(client(), Telixir.Peer.t(), file(), keyword()) :: Telixir.Message.t()
  def send_voice!(client, peer, file, opts \\ []), do: ok!(send_voice(client, peer, file, opts))

  @doc ~S"""
  Sends an audio file, played in the chat's music player:

      {:ok, _message} =
        Telixir.send_audio(:agent_42, "@ana", "jingle.mp3", title: "Jingle", performer: "Us")

  Takes the options of `send_document/4`, plus `:duration` (seconds), `:title` and
  `:performer`.
  """
  @spec send_audio(client(), Telixir.Peer.t(), file(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def send_audio(client, peer, file, opts \\ []),
    do: Media.send_media(client, peer, :audio, file, opts)

  @doc "Like `send_audio/4`, but returns the message or raises `Telixir.Error`."
  @spec send_audio!(client(), Telixir.Peer.t(), file(), keyword()) :: Telixir.Message.t()
  def send_audio!(client, peer, file, opts \\ []), do: ok!(send_audio(client, peer, file, opts))

  @doc ~S"""
  Sends 2 to 10 files as one album: they arrive grouped (with the same `album_id`), the
  caption on the first. Each file is sent as a photo, or tagged `{:video, file}` or
  `{:document, file}`, with its own options as a third element:

      {:ok, [first | _rest]} =
        Telixir.send_album(:agent_42, "@ana", Path.wildcard("listing_12/*.jpg"), caption: "3 rooms")

      Telixir.send_album(:agent_42, "@ana", [
        {:document, "plans/ground.pdf", file_name: "Ground floor.pdf"},
        {:document, "plans/first.pdf", file_name: "First floor.pdf"}
      ])

  An item takes the options its kind takes in `send_photo/4`, `send_video/4` or
  `send_document/4` (`:spoiler`, `:file_name`, `:mime_type`, `:duration`, `:width`,
  `:height`, `:supports_streaming`). The album takes the rest of `send_photo/4`'s, but
  `:buttons`; its `:spoiler` hides every photo and video. Telegram doesn't mix photos and
  documents in one album. A list of the wrong length, or a wrong item, raises
  `ArgumentError`, before anything is uploaded.
  """
  @spec send_album(client(), Telixir.Peer.t(), [album_item()], keyword()) ::
          {:ok, [Telixir.Message.t()]} | {:error, Telixir.Error.t()}
  def send_album(client, peer, files, opts \\ []),
    do: Album.send_album(client, peer, files, opts)

  @doc "Like `send_album/4`, but returns the messages or raises `Telixir.Error`."
  @spec send_album!(client(), Telixir.Peer.t(), [album_item()], keyword()) ::
          [Telixir.Message.t()]
  def send_album!(client, peer, files, opts \\ []),
    do: ok!(send_album(client, peer, files, opts))

  @doc ~S"""
  Downloads the photo or document of `message`, from the DC that stores it:

      {:ok, path} = Telixir.download(message, to: "downloads/house.jpg")
      {:ok, bytes} = Telixir.download(message)

      {:ok, parts} = Telixir.download(message, to: :stream)
      parts |> Stream.into(File.stream!("tour.mp4")) |> Stream.run()

  Options:

    * `:to` - a file path (written as `PATH.<random>.part`, renamed once complete, removed
      otherwise), `:binary` (the default), or `:stream`: a lazy `Stream` of the parts, in
      order, which raises `Telixir.Error` while it's enumerated if a part fails
    * `:max_size` - for `:binary`, the largest file to hold in memory (default 100 MB): a
      bigger one is `:file_too_big`, so download it to a path or a stream
    * `:progress` - `fn got, total -> ... end`, called after each part with the bytes so far
      (`total` is `nil` when Telegram didn't give the size)
    * `:size` - for a photo, the size to fetch, by type (`"m"`, `"x"`, `"y"`, ... see
      `Telixir.Photo`); the largest by default
    * `:parallel` - parts fetched at once, 1 to 16 (default 4)
    * `:timeout` - for the whole download, in ms (default `:infinity`; each part gets 60 s).
      For `:stream`, it starts when the stream is first read

  File references expire after a while: one that did is renewed by fetching the message
  again. A document whose bytes don't add up to its size is an error. Unknown options raise
  `ArgumentError`, and so do bad values.

  A file on another DC uses a session there with the account's login carried over; it closes
  after 5 idle minutes, and logging out ends the login there too.
  """
  @spec download(Telixir.Message.t(), keyword()) :: Download.result()
  def download(%Telixir.Message{} = message, opts \\ []), do: Download.download(message, opts)

  @doc "Like `download/2`, but returns the path, bytes or stream, or raises `Telixir.Error`."
  @spec download!(Telixir.Message.t(), keyword()) :: Path.t() | binary() | Enumerable.t()
  def download!(%Telixir.Message{} = message, opts \\ []), do: ok!(download(message, opts))

  @doc """
  Downloads a `Telixir.Photo` or `Telixir.Document` with `client`: `download/2` without the message,
  for media kept on its own. Takes the same options. An expired file reference can't be
  renewed without the message: it comes back as `:file_reference_expired`.
  """
  @spec download_media(client(), Download.media(), keyword()) :: Download.result()
  def download_media(client, media, opts \\ []), do: Download.download(client, media, opts)

  @doc "Like `download_media/3`, but returns the path, bytes or stream, or raises `Telixir.Error`."
  @spec download_media!(client(), Download.media(), keyword()) ::
          Path.t() | binary() | Enumerable.t()
  def download_media!(client, media, opts \\ []),
    do: ok!(download_media(client, media, opts))

  @doc ~S"""
  Presses a button under `message` (see `Telixir.Message.buttons`), named by its label, by
  `{row, column}` (from 0), or as the `Telixir.Button`:

      {:ok, %Telixir.CallbackAnswer{}} = Telixir.click(message, "Apartment")

    * an inline `:callback` button asks the bot, and returns its `Telixir.CallbackAnswer` (a
      notification, maybe a URL). What the bot does next (send or edit messages) arrives as
      updates: in a `Telixir.conversation/4`, wait for it with `Telixir.Conversation.get_response/2`
      or `get_edit/2`
    * a `:url`, `:login_url` or `:web_app` button returns its URL, without a request
    * a reply-keyboard button sends its label, as tapping it does, and returns that message

  Other buttons (games, payments, sharing a phone, ...) return
  `{:error, %Telixir.Error{type: :button_unsupported}}`; a label that isn't there,
  `:button_not_found` with the labels there are. Option: `:timeout` (default 30 s).
  """
  @spec click(Telixir.Message.t(), button(), keyword()) ::
          {:ok, Telixir.CallbackAnswer.t() | Telixir.Message.t()} | {:error, Telixir.Error.t()}
  defdelegate click(message, button, opts \\ []), to: Click

  @doc "Like `click/3`, but returns the answer or raises `Telixir.Error`."
  @spec click!(Telixir.Message.t(), button(), keyword()) ::
          Telixir.CallbackAnswer.t() | Telixir.Message.t()
  def click!(message, button, opts \\ []),
    do: ok!(Click.click(message, button, opts))

  @doc ~S"""
  Replaces the text of `message`, or the caption of a media message, with `text` (a string
  or `Telixir.Text`), and returns the edited message:

      {:ok, edited} = Telixir.edit_message(message, "Viewing moved to 16:00")

  `message` is a `Telixir.Message` (one known by its chat and id comes from `message/4`), or a
  `Telixir.Callback`: the message whose button was pressed.
  `text` `nil` keeps the text and changes only the buttons:

      Telixir.edit_message(callback, "Type: house", buttons: [])
      Telixir.edit_message(callback, nil, buttons: [[Telixir.Button.callback("Undo", "undo")]])

  Options: `:parse_mode`, `:entities`, `:link_preview` and `:timeout`, as in
  `send_message/4`, and `:buttons`: inline buttons only (Telegram doesn't edit reply
  keyboards), `[]` to take them off. Without `:buttons`, Telegram drops the message's
  buttons. Only your own messages can be edited (in channels, as an admin with the right).
  """
  @spec edit_message(
          Telixir.Message.t() | Telixir.Callback.t(),
          String.t() | Telixir.Text.t() | nil,
          keyword()
        ) :: {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  def edit_message(message, text, opts \\ []),
    do: Edit.edit_message(message, text, opts)

  @doc "Like `edit_message/3`, but returns the message or raises `Telixir.Error`."
  @spec edit_message!(
          Telixir.Message.t() | Telixir.Callback.t(),
          String.t() | Telixir.Text.t() | nil,
          keyword()
        ) :: Telixir.Message.t()
  def edit_message!(message, text, opts \\ []), do: ok!(edit_message(message, text, opts))

  @doc ~S"""
  Answers a press of a callback button (`Telixir.Callback`), as a bot: with nothing (the app's
  spinner stops), a notification, or a dialog:

      :ok = Telixir.answer(callback)
      :ok = Telixir.answer(callback, "Saved")
      :ok = Telixir.answer(callback, "This listing is gone", alert: true)

  Answer each press once, within about 15 seconds. Options:

    * `:alert` - show `text` in a dialog the user closes, not a toast (default `false`)
    * `:url` - a URL for the app to open (games, and `t.me/your_bot?start=...` links)
    * `:cache_time` - seconds the app may reuse this answer for the same press (default 0)
    * `:timeout` - ms (default 30 s)
  """
  @spec answer(Telixir.Callback.t(), String.t() | nil, keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  defdelegate answer(callback, text \\ nil, opts \\ []), to: Callbacks

  @doc "Like `answer/3`, but returns `:ok` or raises `Telixir.Error`."
  @spec answer!(Telixir.Callback.t(), String.t() | nil, keyword()) :: :ok
  def answer!(callback, text \\ nil, opts \\ []),
    do: :ok = ok!(Callbacks.answer(callback, text, opts))

  @doc ~S"""
  The message whose button was pressed, as it is now (its text and buttons), for a press
  that toggles or pages a keyboard:

      def handle_callback(%Telixir.Callback{data: "page:" <> page} = callback, _state) do
        {:ok, message} = Telixir.callback_message(callback)
        Telixir.edit_message(callback, message.text, buttons: MyApp.Listings.page(page))
      end

  It's fetched from Telegram on each call; `{:error, %Telixir.Error{type: :message_not_found}}`
  when it was deleted. Options: `:timeout` (ms, default 30 s).
  """
  @spec callback_message(Telixir.Callback.t(), keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  defdelegate callback_message(callback, opts \\ []),
    to: CallbackMessage,
    as: :message

  @doc "Like `callback_message/2`, but returns the message or raises `Telixir.Error`."
  @spec callback_message!(Telixir.Callback.t(), keyword()) :: Telixir.Message.t()
  def callback_message!(callback, opts \\ []),
    do: ok!(CallbackMessage.message(callback, opts))

  @doc ~S"""
  Deletes messages of `peer`'s chat, given as ids or `Telixir.Message` structs, and returns how
  many Telegram deleted (ids already gone don't count):

      {:ok, 2} = Telixir.delete_messages(:agent_42, "@ana", [sent, 1234])

  Options:

    * `:revoke` - `true` (default) deletes them for everyone where Telegram allows it: your
      own messages, and in private chats the other side's too. `false` deletes them only
      for you (private chats and basic groups; in channels and supergroups a deletion is
      always for everyone)
    * `:timeout` - ms for the whole deletion (default 30 s)

  Ids go 100 per request. In a group or channel, others' messages need the admin right to
  delete them. The client's `Telixir.Handler`s get the deletion (`c:Telixir.Handler.handle_delete/2`),
  as they would from another of your apps.
  """
  @spec delete_messages(client(), Telixir.Peer.t(), message_ids(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Telixir.Error.t()}
  defdelegate delete_messages(client, peer, messages, opts \\ []), to: Delete

  @doc "Like `delete_messages/4`, but returns the count or raises `Telixir.Error`."
  @spec delete_messages!(client(), Telixir.Peer.t(), message_ids(), keyword()) ::
          non_neg_integer()
  def delete_messages!(client, peer, messages, opts \\ []),
    do: ok!(Delete.delete_messages(client, peer, messages, opts))

  @doc ~S"""
  Deletes `message` (for everyone where allowed); options as in `delete_messages/4`:

      :ok = Telixir.delete_message(message)
  """
  @spec delete_message(Telixir.Message.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  defdelegate delete_message(message, opts \\ []), to: Delete

  @doc "Like `delete_message/2`, but raises `Telixir.Error`."
  @spec delete_message!(Telixir.Message.t(), keyword()) :: :ok
  def delete_message!(message, opts \\ []),
    do: ok!(Delete.delete_message(message, opts))

  @doc ~S"""
  Runs `fun` with a conversation in `peer`'s chat (see `Telixir.Conversation`): it sends, then
  waits for what comes back. Returns `{:ok, result_of_fun}`.

      {:ok, answer} =
        Telixir.conversation(:lead_client, "@agent_42", fn conv ->
          Telixir.Conversation.send_message!(conv, "Is the flat on Oudegracht still free?")
          Telixir.Conversation.get_response!(conv).text
        end)

  It listens from the moment it opens, so nothing that arrives early is missed, and closes
  when `fun` returns or raises, or its caller exits. One conversation per chat per client at
  a time: a second returns `{:error, %Telixir.Error{type: :conversation_open}}`. One wait at a
  time in it: a second, from another process, returns `:wait_pending`.

  Options:

    * `:timeout` - ms each wait lasts unless it says otherwise, and to find the peer
      (default 30 s)
    * `:total_timeout` - ms the whole conversation may last (default `:infinity`)
    * `:max_messages` - messages that may wait unread (default 100). Past that, a new one
      goes to the client's handlers instead, and the next wait returns
      `{:error, %Telixir.Error{type: :conversation_overflow}}` once. Edits keep the latest
      `:max_messages` (an older edit is superseded)
    * `:handlers` - `:skip` (default): the `Telixir.Handler`s of this client don't get the
      messages from the other side while the conversation is open, so nothing is handled
      twice; what it took but nobody read goes back to them when it ends. `:also` lets
      them have everything
  """
  @spec conversation(client(), Telixir.Peer.t(), (Conversation.t() -> result), keyword()) ::
          {:ok, result} | {:error, Telixir.Error.t()}
        when result: term()
  defdelegate conversation(client, peer, fun, opts \\ []),
    to: Runner,
    as: :run

  @doc "Like `conversation/4`, but returns what `fun` returns, or raises `Telixir.Error`."
  @spec conversation!(client(), Telixir.Peer.t(), (Conversation.t() -> result), keyword()) ::
          result
        when result: term()
  def conversation!(client, peer, fun, opts \\ []),
    do: ok!(Runner.run(client, peer, fun, opts))

  @doc ~S"""
  The user, group or channel that `peer` names (see `Telixir.Peer`), fresh from Telegram:

      {:ok, %Telixir.Chat{type: :channel, title: title}} = Telixir.get_chat(:agent_42, "t.me/durov")
      {:ok, %Telixir.User{first_name: name}} = Telixir.get_chat(:agent_42, "@ana")

  Options: `:timeout` (ms, default 30 s).
  """
  @spec get_chat(client(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.User.t() | Telixir.Chat.t()} | {:error, Telixir.Error.t()}
  defdelegate get_chat(client, peer, opts \\ []), to: Chats

  @doc "Like `get_chat/3`, but returns the user or chat or raises `Telixir.Error`."
  @spec get_chat!(client(), Telixir.Peer.t(), keyword()) :: Telixir.User.t() | Telixir.Chat.t()
  def get_chat!(client, peer, opts \\ []), do: ok!(Chats.get_chat(client, peer, opts))

  @doc ~S"""
  More about a user, bot, group or channel than `get_chat/3` gives: its bio or description,
  member counts, pinned message, invite link, a bot's description and commands
  (`Telixir.ChatInfo`):

      {:ok, %Telixir.ChatInfo{about: about, members_count: count}} =
        Telixir.get_chat_info(:agent_42, "t.me/durov")

      {:ok, %Telixir.ChatInfo{bot_commands: commands}} = Telixir.get_chat_info(:agent_42, "@listings_bot")

  Options: `:timeout` (ms, default 30 s).
  """
  @spec get_chat_info(client(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.ChatInfo.t()} | {:error, Telixir.Error.t()}
  defdelegate get_chat_info(client, peer, opts \\ []), to: FullInfo, as: :chat_info

  @doc "Like `get_chat_info/3`, but returns the info or raises `Telixir.Error`."
  @spec get_chat_info!(client(), Telixir.Peer.t(), keyword()) :: Telixir.ChatInfo.t()
  def get_chat_info!(client, peer, opts \\ []), do: ok!(FullInfo.chat_info(client, peer, opts))

  @doc ~S"""
  Changes the account's name or bio, and returns the account as it is now:

      {:ok, %Telixir.User{first_name: "Ana"}} =
        Telixir.update_profile(:agent_42, first_name: "Ana", last_name: "", about: "Rentals in Utrecht")

  Give any of `:first_name` (not empty), `:last_name` and `:about` (`""` clears them); the
  ones left out stay. Telegram limits a name to 64 characters and the bio to 70 (140 with
  Premium): longer ones come back as `{:error, %Telixir.Error{type: :about_too_long}}` and the
  like. For a user account; a bot's description is set in @BotFather.

  Options: `:timeout` (ms, default 30 s).
  """
  @spec update_profile(client(), keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  defdelegate update_profile(client, fields), to: Profile, as: :update

  @doc "Like `update_profile/2`, but returns the account or raises `Telixir.Error`."
  @spec update_profile!(client(), keyword()) :: Telixir.User.t()
  def update_profile!(client, fields), do: ok!(Profile.update(client, fields))

  @doc ~S"""
  Sets the account's public username, or removes it with `nil`, and returns the account:

      {:ok, %Telixir.User{username: "ana_rentals"}} = Telixir.set_username(:agent_42, "ana_rentals")

  A username is 5 to 32 of A-Z, a-z, 0-9 and `_`, starting with a letter: anything else
  raises `ArgumentError` before a request. A taken one is
  `{:error, %Telixir.Error{type: :username_occupied}}`.

  Options: `:timeout` (ms, default 30 s).
  """
  @spec set_username(client(), String.t() | nil, keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  defdelegate set_username(client, username, opts \\ []), to: Profile, as: :username

  @doc "Like `set_username/3`, but returns the account or raises `Telixir.Error`."
  @spec set_username!(client(), String.t() | nil, keyword()) :: Telixir.User.t()
  def set_username!(client, username, opts \\ []),
    do: ok!(Profile.username(client, username, opts))

  @doc ~S"""
  The account's contacts, as users with their phone numbers:

      {:ok, contacts} = Telixir.get_contacts(:agent_42)
      Enum.map(contacts, &{&1.first_name, &1.phone})

  For user accounts: Telegram refuses contacts to bots. Options: `:timeout` (ms, default 30 s).
  """
  @spec get_contacts(client(), keyword()) ::
          {:ok, [Telixir.User.t()]} | {:error, Telixir.Error.t()}
  defdelegate get_contacts(client, opts \\ []), to: Contacts, as: :get

  @doc "Like `get_contacts/2`, but returns the users or raises `Telixir.Error`."
  @spec get_contacts!(client(), keyword()) :: [Telixir.User.t()]
  def get_contacts!(client, opts \\ []), do: ok!(Contacts.get(client, opts))

  @doc ~S"""
  Adds people to the account's contacts by phone number, and returns the Telegram user of
  each, in order, or `nil` for a number that isn't on Telegram (or hides itself):

      {:ok, [%Telixir.User{} = ana, nil]} =
        Telixir.add_contacts(:agent_42, [
          %Telixir.Contact{phone: "+31612345678", first_name: "Ana", last_name: "Visser"},
          %Telixir.Contact{phone: "+31687654321", first_name: "Bo"}
        ])

  Adding a contact is what lets a user account message someone by phone number. Each
  contact needs a `phone` and a `first_name`; anything else raises `ArgumentError` before a
  request. Telegram limits how many numbers an account may add (a `:flood_wait` error past
  that). For user accounts. Options: `:timeout` (ms, default 30 s).
  """
  @spec add_contacts(client(), [Telixir.Contact.t()], keyword()) ::
          {:ok, [Telixir.User.t() | nil]} | {:error, Telixir.Error.t()}
  defdelegate add_contacts(client, contacts, opts \\ []), to: Contacts, as: :add

  @doc "Like `add_contacts/3`, but returns the users or raises `Telixir.Error`."
  @spec add_contacts!(client(), [Telixir.Contact.t()], keyword()) :: [Telixir.User.t() | nil]
  def add_contacts!(client, contacts, opts \\ []),
    do: ok!(Contacts.add(client, contacts, opts))

  @doc ~S"""
  Removes users from the account's contacts:

      :ok = Telixir.delete_contacts(:agent_42, ["@ana_visser", 7])

  For user accounts. Options: `:timeout` (ms, default 30 s, for all of them).
  """
  @spec delete_contacts(client(), [Telixir.Peer.t()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  defdelegate delete_contacts(client, users, opts \\ []), to: Contacts, as: :delete

  @doc "Like `delete_contacts/3`, but raises `Telixir.Error`."
  @spec delete_contacts!(client(), [Telixir.Peer.t()], keyword()) :: :ok
  def delete_contacts!(client, users, opts \\ []), do: ok!(Contacts.delete(client, users, opts))

  @doc ~S"""
  Blocks a user (or a chat): they can't message the account any more, and a bot stops
  getting their messages.

      :ok = Telixir.block(:agent_42, "@spam_seller")

  Options: `:timeout` (ms, default 30 s). Undo with `unblock/3`.
  """
  @spec block(client(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def block(client, peer, opts \\ []), do: Contacts.block(client, peer, true, opts)

  @doc "Like `block/3`, but raises `Telixir.Error`."
  @spec block!(client(), Telixir.Peer.t(), keyword()) :: :ok
  def block!(client, peer, opts \\ []), do: ok!(block(client, peer, opts))

  @doc "Unblocks what `block/3` blocked. Options: `:timeout` (ms, default 30 s)."
  @spec unblock(client(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def unblock(client, peer, opts \\ []), do: Contacts.block(client, peer, false, opts)

  @doc "Like `unblock/3`, but raises `Telixir.Error`."
  @spec unblock!(client(), Telixir.Peer.t(), keyword()) :: :ok
  def unblock!(client, peer, opts \\ []), do: ok!(unblock(client, peer, opts))

  @doc ~S"""
  Users, groups and channels whose name or username matches `query`: the account's own
  chats and contacts first, then public ones.

      {:ok, found} = Telixir.search_chats(:agent_42, "utrecht rentals", limit: 10)

  Options: `:limit` (1 to 100, default 20), `:timeout` (ms, default 30 s). For user accounts.
  """
  @spec search_chats(client(), String.t(), keyword()) ::
          {:ok, [Telixir.User.t() | Telixir.Chat.t()]} | {:error, Telixir.Error.t()}
  defdelegate search_chats(client, query, opts \\ []), to: ChatSearch

  @doc "Like `search_chats/3`, but returns what it found or raises `Telixir.Error`."
  @spec search_chats!(client(), String.t(), keyword()) :: [Telixir.User.t() | Telixir.Chat.t()]
  def search_chats!(client, query, opts \\ []),
    do: ok!(ChatSearch.search_chats(client, query, opts))

  @doc ~S"""
  Messages that contain `query`, in all the account's chats, newest first, as a lazy
  `Stream` (search in one chat with `stream_messages/3`'s `:search`):

      Telixir.search_messages(:agent_42, "3 rooms", chats: :channels)
      |> Enum.take(20)

  Pages of 100 are asked as the stream is read. Options:

    * `:limit` - the most messages to give (default `:infinity`)
    * `:chats` - `:all` (default), `:users` (private chats), `:groups` or `:channels`
    * `:timeout` - per page, in ms (default 30 s)

  A failed page raises `Telixir.Error` while the stream is read. For user accounts: Telegram
  refuses it to bots.
  """
  @spec search_messages(client(), String.t(), keyword()) :: Enumerable.t()
  def search_messages(client, query, opts \\ []), do: Search.stream(client, query, opts)

  @doc ~S"""
  Forwards `messages` to the chat `to`, and returns the new messages there, in order, with
  `nil` for one Telegram skipped (a deleted message, a service message):

      {:ok, [copy]} = Telixir.forward_messages(:agent_42, "@bob", [listing_message])
      {:ok, copies} = Telixir.forward_messages(:agent_42, "@bob", [120, 121], from: "@ana")

  `messages` are `Telixir.Message`s of one chat, or message ids with `from:` (the chat they're in).
  100 go per request, each with a random id kept across retries, so a retry never forwards
  twice. When a request after the first 100 fails, the error comes back, and the messages
  forwarded before it stay forwarded. Options:

    * `:silent` - no notification
    * `:drop_author` - as if sent by this account, without "Forwarded from"
    * `:drop_captions` - media without their captions (implies `:drop_author`, as in the apps)
    * `:schedule` - a `DateTime` to forward them at instead of now; the messages returned are
      the scheduled ones
    * `:timeout` - for the whole call, in ms (default 30 s)

  Messages of several chats, ids without `from:`, or an empty list raise `ArgumentError`.
  Telegram answers `MESSAGE_ID_INVALID` when none of the messages can be forwarded.
  """
  @spec forward_messages(
          client(),
          Telixir.Peer.t(),
          [Telixir.Message.t() | pos_integer()],
          keyword()
        ) ::
          {:ok, [Telixir.Message.t() | nil]} | {:error, Telixir.Error.t()}
  def forward_messages(client, to, messages, opts \\ []),
    do: Forward.forward_messages(client, to, messages, opts)

  @doc "Like `forward_messages/4`, but returns the messages or raises `Telixir.Error`."
  @spec forward_messages!(
          client(),
          Telixir.Peer.t(),
          [Telixir.Message.t() | pos_integer()],
          keyword()
        ) ::
          [Telixir.Message.t() | nil]
  def forward_messages!(client, to, messages, opts \\ []),
    do: ok!(Forward.forward_messages(client, to, messages, opts))

  @doc """
  Pins `message` in its chat. Options: `:silent` (no notification), `:for_me_only` (in a
  private chat, pinned on this side only), `:timeout` (ms, default 30 s).

      :ok = Telixir.pin_message(message, silent: true)
  """
  @spec pin_message(Telixir.Message.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def pin_message(%Telixir.Message{} = message, opts \\ []),
    do: MessageActions.pin(message, true, opts)

  @doc "Like `pin_message/2`, but raises `Telixir.Error`."
  @spec pin_message!(Telixir.Message.t(), keyword()) :: :ok
  def pin_message!(message, opts \\ []), do: ok!(pin_message(message, opts))

  @doc """
  Unpins `message`. Options: `:timeout` (ms, default 30 s).
  """
  @spec unpin_message(Telixir.Message.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def unpin_message(%Telixir.Message{} = message, opts \\ []),
    do: MessageActions.pin(message, false, opts)

  @doc "Like `unpin_message/2`, but raises `Telixir.Error`."
  @spec unpin_message!(Telixir.Message.t(), keyword()) :: :ok
  def unpin_message!(message, opts \\ []), do: ok!(unpin_message(message, opts))

  @doc ~S"""
  Sets this account's reaction to `message`, or reactions with Premium:

      :ok = Telixir.react(message, "👍")
      :ok = Telixir.react(message, ["👍", "🔥"], big: true)
      :ok = Telixir.react(message, nil)                     # takes this account's reactions off

  A reaction is an emoji or `{:custom, document_id}` (a custom emoji, with Premium). Options:
  `:big` (the large animation), `:timeout` (ms for the whole call, default 30 s). Telegram
  refuses a reaction the chat doesn't allow (`REACTION_INVALID`). Anything else raises
  `ArgumentError`, paid reactions (Telegram Stars) included: they're another request. The
  message's `reactions` show them once it's fetched again.
  """
  @spec react(Telixir.Message.t(), reactions(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def react(%Telixir.Message{} = message, reactions, opts \\ []),
    do: MessageActions.react(message, reactions, opts)

  @doc "Like `react/3`, but raises `Telixir.Error`."
  @spec react!(Telixir.Message.t(), reactions(), keyword()) :: :ok
  def react!(message, reactions, opts \\ []), do: ok!(react(message, reactions, opts))

  @doc """
  Marks the chat `peer` as read: everything (the default), or up to `max_id:` (a message id).
  Options: `:max_id`, `:timeout` (ms, default 30 s).

      :ok = Telixir.mark_read(:agent_42, "@ana")
  """
  @spec mark_read(client(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def mark_read(client, peer, opts \\ []), do: MessageActions.mark_read(client, peer, opts)

  @doc "Like `mark_read/3`, but raises `Telixir.Error`."
  @spec mark_read!(client(), Telixir.Peer.t(), keyword()) :: :ok
  def mark_read!(client, peer, opts \\ []), do: ok!(MessageActions.mark_read(client, peer, opts))

  @doc ~S"""
  Shows a chat action to the other side, such as "typing…", until a message is sent or about
  6 seconds pass:

      :ok = Telixir.send_action(:agent_42, "@ana", :upload_photo)

  Actions: `:typing`, `:record_voice`, `:record_video`, `:record_round`, `:choose_sticker`,
  `:choose_contact`, `:location`, `:upload_photo`, `:upload_video`, `:upload_document`,
  `:upload_voice`, `:upload_round`, and `:cancel`. Another raises `ArgumentError`. Options:
  `:timeout` (ms, default 30 s).
  """
  @spec send_action(client(), Telixir.Peer.t(), atom(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def send_action(client, peer, action, opts \\ []),
    do: Typing.send_action(client, peer, action, opts)

  @doc "Like `send_action/4`, but raises `Telixir.Error`."
  @spec send_action!(client(), Telixir.Peer.t(), atom(), keyword()) :: :ok
  def send_action!(client, peer, action, opts \\ []),
    do: ok!(Typing.send_action(client, peer, action, opts))

  @doc ~S"""
  Shows "typing…" (or another action, `action:`) in `peer` while `fun` runs, and returns what
  it returns:

      {:ok, answer} = Telixir.typing(:agent_42, "@ana", fn -> Listings.render(query) end)
      Telixir.send_message(:agent_42, "@ana", answer)

  The action is sent as `fun` starts, then every 4.5 s, then cancelled when `fun` returns,
  raises or exits. None of that waits on Telegram, and those sends are best effort: one that
  fails doesn't stop `fun`. A peer that can't be resolved is `{:error, %Telixir.Error{}}`, and
  `fun` doesn't run. Options:

    * `:action` - see `send_action/4` (default `:typing`)
    * `:every` - ms between sends, from 1_000 to 5_500 (default 4_500; Telegram shows an
      action for about 6 s)
    * `:timeout` - ms to resolve `peer` (default 30 s)
  """
  @spec typing(client(), Telixir.Peer.t(), (-> result), keyword()) ::
          {:ok, result} | {:error, Telixir.Error.t()}
        when result: term()
  def typing(client, peer, fun, opts \\ []), do: Typing.typing(client, peer, fun, opts)

  @doc "Like `typing/4`, but returns what `fun` returns, or raises `Telixir.Error`."
  @spec typing!(client(), Telixir.Peer.t(), (-> result), keyword()) :: result when result: term()
  def typing!(client, peer, fun, opts \\ []), do: ok!(Typing.typing(client, peer, fun, opts))

  @doc ~S"""
  Messages of the chat `peer`, by id, in the order asked: `nil` for an id with no message there
  (deleted, or of another chat).

      {:ok, [first, nil, third]} = Telixir.get_messages(:agent_42, "@ana", [120, 121, 122])

  Any number of ids (asked 100 at a time). Options: `:timeout` (ms, default 30 s). A list that
  isn't positive integers raises `ArgumentError`.
  """
  @spec get_messages(client(), Telixir.Peer.t(), [pos_integer()], keyword()) ::
          {:ok, [Telixir.Message.t() | nil]} | {:error, Telixir.Error.t()}
  def get_messages(client, peer, ids, opts \\ []),
    do: History.ById.get_messages(client, peer, ids, opts)

  @doc "Like `get_messages/4`, but returns the messages or raises `Telixir.Error`."
  @spec get_messages!(client(), Telixir.Peer.t(), [pos_integer()], keyword()) :: [
          Telixir.Message.t() | nil
        ]
  def get_messages!(client, peer, ids, opts \\ []),
    do: ok!(get_messages(client, peer, ids, opts))

  @doc ~S"""
  The messages of the chat `peer`, newest first, as a lazy `Stream`:

      Telixir.stream_messages(:agent_42, "@ana", limit: 50)
      |> Enum.filter(& &1.outgoing?)

      Telixir.stream_messages(:agent_42, "t.me/listings", search: "3 rooms")
      |> Stream.map(& &1.text)
      |> Enum.take(10)

  Pages of 100 are asked as the stream is read, and nothing before. Options:

    * `:limit` - the most messages to give (default `:infinity`: the whole history)
    * `:offset_id` - start before this message id (default 0: the newest)
    * `:min_id`, `:max_id` - only messages with ids above / below these (default 0: no bound)
    * `:search` - only messages matching this text (`messages.search`; not empty)
    * `:timeout` - per page, in ms (default 30 s)

  A page that fails raises `Telixir.Error` while the stream is read; so does a peer that can't be
  resolved. Flood waits are slept through as for `invoke/3`. Bad options raise
  `ArgumentError` at once.
  """
  @spec stream_messages(client(), Telixir.Peer.t(), keyword()) :: Enumerable.t()
  def stream_messages(client, peer, opts \\ []), do: History.stream_messages(client, peer, opts)

  @doc ~S"""
  The account's chats, most recent first, each a `Telixir.Dialog` with its latest message, as a lazy
  `Stream`:

      Telixir.stream_dialogs(:agent_42)
      |> Stream.filter(&(&1.unread_count > 0))
      |> Enum.map(& &1.chat_id)

  Each chat is given once. Options: `:limit` (default `:infinity`), `:archived` (`false`, the
  default, for the main list; `true` for the archive; `:all` for both), `:timeout` (per page of
  100, ms, default 30 s). Errors raise `Telixir.Error` while the stream is read.
  """
  @spec stream_dialogs(client(), keyword()) :: Enumerable.t()
  def stream_dialogs(client, opts \\ []), do: Dialogs.stream(client, opts)

  @doc ~S"""
  The members of a group or channel, each a `Telixir.Member`, as a lazy `Stream`:

      Telixir.stream_members(:bot, chat) |> Enum.count()
      Telixir.stream_members(:bot, chat, filter: :admins) |> Enum.map(& &1.user_id)
      Telixir.stream_members(:bot, chat, search: "ana", limit: 10) |> Enum.to_list()

  Options:

    * `:filter` - `:all` (default), `:admins`, `:bots`, `:banned` or `:restricted`
    * `:search` - only members whose name or username contains this text (with `:all`,
      `:banned` or `:restricted`)
    * `:limit` - the most members to give (default `:infinity`)
    * `:timeout` - per page of 200, in ms (default 30 s)

  Listing a channel's subscribers, or the banned and restricted, needs an admin. Telegram
  caps how many of a big group's members one filter gives (`:search` reaches others), and
  lower for accounts that aren't admins. A basic group's members come in one request, its creator and admins with them,
  and it has no banned or restricted members. Errors raise `Telixir.Error` while the stream is
  read; bad options raise `ArgumentError` at once.
  """
  @spec stream_members(client(), Telixir.Peer.t(), keyword()) :: Enumerable.t()
  def stream_members(client, chat, opts \\ []), do: Listing.stream(client, chat, opts)

  @doc ~S"""
  `user`'s place in the group or channel `chat`, as a `Telixir.Member`:

      {:ok, %Telixir.Member{status: :admin, rights: rights}} = Telixir.get_member(:bot, chat, "@ana")

  Someone not in the chat is `{:error, %Telixir.Error{type: :user_not_participant}}`. Options:
  `:timeout` (ms, default 30 s).
  """
  @spec get_member(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Member.t()} | {:error, Telixir.Error.t()}
  def get_member(client, chat, user, opts \\ []), do: Lookup.get(client, chat, user, opts)

  @doc "Like `get_member/4`, but returns the member or raises `Telixir.Error`."
  @spec get_member!(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) :: Telixir.Member.t()
  def get_member!(client, chat, user, opts \\ []),
    do: ok!(Lookup.get(client, chat, user, opts))

  @doc ~S"""
  Bans `user` from the group or channel `chat`: they're removed, and can't come back by a
  link until `unban/4`.

      :ok = Telixir.ban(:bot, chat, "@spammer")
      :ok = Telixir.ban(:bot, chat, user, until: DateTime.add(DateTime.utc_now(), 7, :day))

  Options: `:until` (a `DateTime`; default forever: Telegram also reads a date under 30 s or
  over 366 days away as forever), `:timeout` (ms, default 30 s). Needs an admin with the
  right to ban. A basic group has no bans: it removes the member, and a ban with `:until`
  returns `{:error, %Telixir.Error{type: :supergroup_required}}`.
  """
  @spec ban(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def ban(client, chat, user, opts \\ []), do: Members.ban(client, chat, user, opts)

  @doc "Like `ban/4`, but returns `:ok` or raises `Telixir.Error`."
  @spec ban!(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) :: :ok
  def ban!(client, chat, user, opts \\ []), do: ok!(Members.ban(client, chat, user, opts))

  @doc ~S"""
  Lifts `user`'s ban, and any restrictions, in the group or channel `chat`: they may join
  again (they aren't added back). A basic group keeps no bans, so there it's always `:ok`.
  Options: `:timeout` (ms, default 30 s).
  """
  @spec unban(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def unban(client, chat, user, opts \\ []), do: Members.unban(client, chat, user, opts)

  @doc "Like `unban/4`, but returns `:ok` or raises `Telixir.Error`."
  @spec unban!(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) :: :ok
  def unban!(client, chat, user, opts \\ []), do: ok!(Members.unban(client, chat, user, opts))

  @doc ~S"""
  Removes `user` from the group or channel `chat`, without a ban: they may join again.

      :ok = Telixir.kick(:bot, message.chat_id, message.sender_id)

  A supergroup or channel can't remove without banning, so this bans and lifts the ban at
  once (two requests, as Telethon and the Bot API do). Options: `:timeout` (ms, default 30 s,
  for both).
  """
  @spec kick(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def kick(client, chat, user, opts \\ []), do: Members.kick(client, chat, user, opts)

  @doc "Like `kick/4`, but returns `:ok` or raises `Telixir.Error`."
  @spec kick!(client(), Telixir.Peer.t(), Telixir.Peer.t(), keyword()) :: :ok
  def kick!(client, chat, user, opts \\ []), do: ok!(Members.kick(client, chat, user, opts))

  @doc ~S"""
  Restricts what `user` may do in the supergroup `chat`: `restrictions` are what they may no
  longer do, from `Telixir.Member.restrictions/0`. They replace any restrictions before; `[]` lifts
  them all.

      :ok = Telixir.restrict(:bot, chat, "@ana", [:send_media, :send_polls])
      :ok = Telixir.restrict(:bot, chat, "@ana", [:send_messages], until: in_one_hour)

  Options: `:until` (a `DateTime`; default forever), `:timeout` (ms, default 30 s). A basic
  group returns `{:error, %Telixir.Error{type: :supergroup_required}}`. An unknown restriction
  raises `ArgumentError`.
  """
  @spec restrict(client(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def restrict(client, chat, user, restrictions, opts \\ []),
    do: Members.restrict(client, chat, user, restrictions, opts)

  @doc "Like `restrict/5`, but returns `:ok` or raises `Telixir.Error`."
  @spec restrict!(client(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) :: :ok
  def restrict!(client, chat, user, restrictions, opts \\ []),
    do: ok!(Members.restrict(client, chat, user, restrictions, opts))

  @doc ~S"""
  Makes `user` an admin of the group or channel `chat` with `rights`, from
  `Telixir.Member.admin_rights/0`; `[]` makes them a member again.

      :ok = Telixir.promote(:bot, chat, "@ana", [:delete_messages, :ban_users, :pin_messages], rank: "Mod")
      :ok = Telixir.promote(:bot, chat, "@ana", [])

  The rights replace any before, and can't go beyond the account's own. Options: `:rank` (the
  title next to their name), `:timeout` (ms, default 30 s). A basic group's admins have no
  separate rights: any non-empty list makes an admin there, and a `:rank` returns
  `{:error, %Telixir.Error{type: :supergroup_required}}`. An unknown right raises `ArgumentError`.
  """
  @spec promote(client(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def promote(client, chat, user, rights, opts \\ []),
    do: Members.promote(client, chat, user, rights, opts)

  @doc "Like `promote/5`, but returns `:ok` or raises `Telixir.Error`."
  @spec promote!(client(), Telixir.Peer.t(), Telixir.Peer.t(), [atom()], keyword()) :: :ok
  def promote!(client, chat, user, rights, opts \\ []),
    do: ok!(Members.promote(client, chat, user, rights, opts))

  @doc ~S"""
  Joins a group or channel: a public one by its `Telixir.Peer` (`"@name"`, `"t.me/name"`), or any
  by its invite link (`"https://t.me/+..."`, the older `"t.me/joinchat/..."`). Returns the
  chat:

      {:ok, %Telixir.Chat{} = chat} = Telixir.join_chat(:agent_42, "https://t.me/+AbCdEf123")

  A link that asks an admin first returns `{:error, %Telixir.Error{type: :invite_request_sent}}`;
  one already joined, `:user_already_participant`. Options: `:timeout` (ms, default 30 s).
  """
  @spec join_chat(client(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Chat.t()} | {:error, Telixir.Error.t()}
  def join_chat(client, target, opts \\ []), do: Membership.join(client, target, opts)

  @doc "Like `join_chat/3`, but returns the chat or raises `Telixir.Error`."
  @spec join_chat!(client(), Telixir.Peer.t(), keyword()) :: Telixir.Chat.t()
  def join_chat!(client, target, opts \\ []), do: ok!(Membership.join(client, target, opts))

  @doc """
  Leaves the group or channel `chat`. Options: `:timeout` (ms, default 30 s).
  """
  @spec leave_chat(client(), Telixir.Peer.t(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def leave_chat(client, chat, opts \\ []), do: Membership.leave(client, chat, opts)

  @doc "Like `leave_chat/3`, but returns `:ok` or raises `Telixir.Error`."
  @spec leave_chat!(client(), Telixir.Peer.t(), keyword()) :: :ok
  def leave_chat!(client, chat, opts \\ []), do: ok!(Membership.leave(client, chat, opts))

  @doc ~S"""
  Makes a new invite link to the group or channel `chat` (an admin's), as a `Telixir.Invite`:

      {:ok, %Telixir.Invite{link: link}} =
        Telixir.create_invite_link(:bot, chat, expires: in_one_day, usage_limit: 10, title: "Fair")

  Options:

    * `:expires` - a `DateTime` after which it stops working (default never)
    * `:usage_limit` - how many may join by it, 1 to 99,999 (default any number)
    * `:request_needed` - joining asks an admin first (default `false`; not with
      `:usage_limit`)
    * `:title` - its name in the chat's list of links
    * `:timeout` - ms (default 30 s)
  """
  @spec create_invite_link(client(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Invite.t()} | {:error, Telixir.Error.t()}
  def create_invite_link(client, chat, opts \\ []),
    do: InviteLinks.create(client, chat, opts)

  @doc "Like `create_invite_link/3`, but returns the invite or raises `Telixir.Error`."
  @spec create_invite_link!(client(), Telixir.Peer.t(), keyword()) :: Telixir.Invite.t()
  def create_invite_link!(client, chat, opts \\ []),
    do: ok!(InviteLinks.create(client, chat, opts))

  @doc ~S"""
  Sets the bot's command menu, the list Telegram shows when a user types `/`. `commands`
  are `{command, description}` pairs, in order (a leading `/` is dropped): a command is 1 to
  32 lowercase letters, digits or underscores, a description 1 to 256 characters, and a menu
  holds at most 100. Setting a menu replaces the one of the same scope and language.

      :ok = Telixir.set_commands(:bot, [{"start", "Start over"}, {"offer", "Find homes"}])
      :ok = Telixir.set_commands(:bot, [{"ban", "Ban the replied user"}], scope: :group_admins)
      :ok = Telixir.set_commands(:bot, [{"start", "Opnieuw beginnen"}], lang: "nl")

  Options:
    * `:scope` - who sees it (default `:default`, everyone): `:private_chats`,
      `:group_chats`, `:group_admins`, `{:chat, chat}`, `{:chat_admins, chat}` or
      `{:chat_member, chat, user}`. Telegram shows a user the narrowest scope's menu
    * `:lang` - a two-letter language code: the menu for users with that language
      (default `""`, everyone else)
    * `:timeout` - ms for the whole call (default 30 000)

  A bad command, description or option raises `ArgumentError` before anything is sent.
  """
  @spec set_commands(client(), [BotCommands.command()], keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def set_commands(client, commands, opts \\ []), do: BotCommands.set(client, commands, opts)

  @doc "Like `set_commands/3`, but returns `:ok` or raises `Telixir.Error`."
  @spec set_commands!(client(), [BotCommands.command()], keyword()) :: :ok
  def set_commands!(client, commands, opts \\ []),
    do: ok!(BotCommands.set(client, commands, opts))

  @doc """
  The bot's command menu for exactly one scope and language (`:scope`, `:lang`, `:timeout`,
  as `set_commands/3` takes them), as `{command, description}` pairs: `[]` when that scope
  has none, even if a wider one does.
  """
  @spec get_commands(client(), keyword()) ::
          {:ok, [BotCommands.command()]} | {:error, Telixir.Error.t()}
  def get_commands(client, opts \\ []), do: BotCommands.get(client, opts)

  @doc "Like `get_commands/2`, but returns the commands or raises `Telixir.Error`."
  @spec get_commands!(client(), keyword()) :: [BotCommands.command()]
  def get_commands!(client, opts \\ []), do: ok!(BotCommands.get(client, opts))

  @doc """
  Removes the bot's command menu of one scope and language (`:scope`, `:lang`, `:timeout`,
  as `set_commands/3` takes them): users then see the next wider scope's.
  """
  @spec delete_commands(client(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  def delete_commands(client, opts \\ []), do: BotCommands.delete(client, opts)

  @doc "Like `delete_commands/2`, but returns `:ok` or raises `Telixir.Error`."
  @spec delete_commands!(client(), keyword()) :: :ok
  def delete_commands!(client, opts \\ []), do: ok!(BotCommands.delete(client, opts))

  @doc "Logs in (or signs up) with callbacks. See `Telixir.Auth.login/2`."
  @spec login(client(), keyword()) :: Telixir.Auth.login_result()
  defdelegate login(client, opts), to: Telixir.Auth

  @doc """
  Like `login/2`, but returns the user or raises `Telixir.Error` (`:password_required` when 2FA
  is on and no `:password` was given).
  """
  @spec login!(client(), keyword()) :: Telixir.User.t()
  def login!(client, opts), do: logged_in!(Telixir.Auth.login(client, opts))

  @doc "Logs in by QR code (scanned in a logged-in Telegram app). See `Telixir.Auth.qr_login/2`."
  @spec qr_login(client(), keyword()) :: Telixir.Auth.login_result()
  defdelegate qr_login(client, opts), to: Telixir.Auth

  @doc "Like `qr_login/2`, but returns the user or raises `Telixir.Error`, as `login!/2` does."
  @spec qr_login!(client(), keyword()) :: Telixir.User.t()
  def qr_login!(client, opts), do: logged_in!(Telixir.Auth.qr_login(client, opts))

  @doc """
  The logged-in user (or bot). Fetched once, then kept until the next login or logout, so
  calling it often costs nothing; `refresh: true` fetches it again (after the account
  changed its name, say).
  """
  @spec me(client(), keyword()) :: {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  defdelegate me(client, opts \\ []), to: Requests

  @doc "Like `me/2`, but returns the user or raises `Telixir.Error`."
  @spec me!(client(), keyword()) :: Telixir.User.t()
  def me!(client, opts \\ []), do: ok!(Requests.me(client, opts))

  @doc "Whether the client has a logged-in user (from its storage; no request)."
  @spec authorized?(client()) :: boolean()
  defdelegate authorized?(client), to: Requests

  @doc ~S"""
  Makes the caller receive the account's updates, in order, until `unsubscribe/1` or the
  caller exits:

      :ok = Telixir.subscribe(:agent_42)

      receive do
        {:telixir_update, :agent_42, %{_: :updateNewMessage, message: message}, %{users: users}} ->
          message.message
      end

  `update` is the raw TL `Update`; the users and chats it refers to come alongside. Updates
  arrive once the client is logged in. Several processes can subscribe, and subscribing
  twice delivers once.

  When it starts, the client catches up on what it missed while it was stopped, and delivers
  that to whoever is subscribed then. You can subscribe before the client starts: start the
  subscribing process before `{Telixir, ...}` in your supervisor, or call `subscribe/1` before
  `start_link/1`. Subscriptions belong to the subscriber, so they also survive client
  restarts.

  Each update arrives once, also across a normal restart. If the client crashes or the node
  dies abruptly, the updates of the last few seconds before it come again after the restart
  (where the client stands is saved every 5 seconds), so dedupe by chat and message id where
  acting twice matters. Updates are plain messages and the client never waits for the
  subscriber: keep it quick and hand slow work to another process.
  """
  @spec subscribe(client()) :: :ok
  defdelegate subscribe(client), to: Subscribers

  @doc "Stops `subscribe/1` for the caller."
  @spec unsubscribe(client()) :: :ok
  defdelegate unsubscribe(client), to: Subscribers

  @doc """
  Logs out: the auth key stops working for this account on the server too. Options:
  `:timeout` (ms, default 30 s).
  """
  @spec log_out(client(), keyword()) :: :ok | {:error, Telixir.Error.t()}
  defdelegate log_out(client, opts \\ []), to: Requests

  @doc "Like `log_out/2`, but raises `Telixir.Error`."
  @spec log_out!(client(), keyword()) :: :ok
  def log_out!(client, opts \\ []), do: ok!(Requests.log_out(client, opts))

  defp checked!(request) do
    case Check.check(Telixir.TL.Api, request) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, "Telixir.invoke/3: " <> message
    end
  end

  # Without the hint: hints are often close to the password, and an exception's message ends
  # up in crash logs and error trackers. login/2 returns it.
  defp logged_in!({:password_required, _step}) do
    message =
      "2FA is on: pass :password, or call Telixir.Auth.check_password/3 " <>
        "(login/2 returns the password's hint)"

    raise Telixir.Error.new(:password_required, message)
  end

  defp logged_in!(result), do: ok!(result)

  defp ok!(:ok), do: :ok
  defp ok!({:ok, value}), do: value
  defp ok!({:error, error}), do: raise(error)
end
