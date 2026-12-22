defmodule Telixir.Message do
  # The message type composes the other public types (users, chats, entities, photos,
  # documents, buttons), and its spec names each of them: that's what the count measures.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  A message in a private chat, group or channel.

    * `id` - unique within its chat (`chat_id`)
    * `chat_id`, `chat` - where it is: a Bot API style id (`Telixir.Peer`), and the `Telixir.User` or
      `Telixir.Chat` when the answer it came with included it (else `nil`)
    * `sender_id`, `sender` - who sent it, the same way; `nil` for channel posts, and for
      your own private messages when the account's id isn't known (`from_tl/4`)
    * `text` - the text, or the caption of media (`""` when there's none); `nil` for service
      messages (someone joined, a title changed, ...), whose TL `action` is in `action`
    * `outgoing?` - sent by this account. In Saved Messages (the chat with yourself)
      Telegram marks messages as not outgoing; they're all yours, so they count as outgoing
      when the message was built knowing the account's id (`from_tl/4`)
    * `date`, `edit_date` - `DateTime`s in UTC (`edit_date` is `nil` when never edited)
    * `reply_to_id` - the id of the message it replies to, or `nil`
    * `forwarded_from` - for a forwarded message, where it first came from:
      `%{id: 7, name: nil, date: ~U[...]}`. `id` is the original sender or channel (Bot API
      style), `nil` when they hide their account from forwards; then `name` is the name they
      show. `nil` for a message that isn't forwarded, and for your own message forwarded
      into your Saved Messages (Telegram adds no header there)
    * `entities` - its `Telixir.Entity` list (bold, links, mentions, ...); `Telixir.Entity.text/2`
      gives the text one covers, `Telixir.Text.to_markdown/1` and `to_html/1` the whole message
    * `media` - a `Telixir.Photo`, `Telixir.Document`, `Telixir.Contact` or `Telixir.Location`; other media (a
      poll, a venue, a link preview, ...) as its TL `MessageMedia`; `nil` for none
    * `album_id` - shared by the messages of one album (photos sent together), else `nil`
    * `buttons` - the `Telixir.Button`s under it, by row (`[]` for none); press one with
      `Telixir.click/3`
    * `reactions` - its reactions, most first: `%{reaction: "👍", count: 3, chosen?: true}`
      (`chosen?`: one of yours; `nil` when Telegram left that out, as in the shared copies
      channel updates carry), a custom emoji as `{:custom, document_id}`, paid ones as
      `:paid`; `[]` for none. React with `Telixir.react/3`
    * `pinned?` - pinned in its chat (`Telixir.pin_message/2`)
    * `client` - the client it came from, so `Telixir.reply/3` needs nothing else
    * `raw` - the TL `Message`; left out of `inspect/1`
  """

  alias Telixir.Client.MessageParts

  @derive {Inspect, except: [:raw]}
  @enforce_keys [:id, :chat_id]
  defstruct [
    :id,
    :chat_id,
    :chat,
    :sender_id,
    :sender,
    :text,
    :date,
    :edit_date,
    :reply_to_id,
    :forwarded_from,
    :media,
    :album_id,
    :action,
    :client,
    outgoing?: false,
    pinned?: false,
    entities: [],
    buttons: [],
    reactions: [],
    raw: nil
  ]

  @type t :: %__MODULE__{
          id: integer(),
          chat_id: integer(),
          chat: Telixir.User.t() | Telixir.Chat.t() | nil,
          sender_id: integer() | nil,
          sender: Telixir.User.t() | Telixir.Chat.t() | nil,
          text: String.t() | nil,
          date: DateTime.t() | nil,
          edit_date: DateTime.t() | nil,
          reply_to_id: integer() | nil,
          forwarded_from: forward() | nil,
          media:
            Telixir.Photo.t()
            | Telixir.Document.t()
            | Telixir.Contact.t()
            | Telixir.Location.t()
            | map()
            | nil,
          album_id: integer() | nil,
          action: map() | nil,
          client: term(),
          outgoing?: boolean(),
          pinned?: boolean(),
          entities: [Telixir.Entity.t()],
          buttons: [[Telixir.Button.t()]],
          reactions: [reaction()],
          raw: map() | nil
        }

  @typedoc "Where a forwarded message first came from (see `forwarded_from`)."
  @type forward :: %{id: integer() | nil, name: String.t() | nil, date: DateTime.t() | nil}

  @typedoc "A reaction to a message, its count, and whether it's one of this account's."
  @type reaction :: %{
          reaction: String.t() | {:custom, integer()} | :paid,
          count: non_neg_integer(),
          chosen?: boolean() | nil
        }

  @typedoc """
  What a message came with: any map whose `users` and `chats` (both optional) list the users
  and chats it refers to, such as the `Updates` object or a delivery's entities.
  """
  @type entities :: map()

  @doc """
  Builds a message from a TL `message` or `messageService`, with the users and chats that came
  with it, for `client`. Returns `nil` for `messageEmpty`.

  `self_id` is the account's user id, when known: a message in the chat with that id (Saved
  Messages) is outgoing, whatever Telegram's `out` flag says.

  ## Examples

      iex> raw = %{_: :message, id: 3, peer_id: %{_: :peerUser, user_id: 7}, from_id: nil,
      ...>   flags: [], message: "hi", date: 0, edit_date: nil, reply_to: nil, entities: nil,
      ...>   media: nil}
      iex> message = Telixir.Message.from_tl(raw, %{users: [], chats: []}, :agent_42)
      iex> {message.chat_id, message.sender_id, message.text, message.client}
      {7, 7, "hi", :agent_42}
      iex> Telixir.Message.from_tl(raw, %{}, :agent_42, 7).outgoing?
      true
      iex> Telixir.Message.from_tl(%{raw | flags: [:out]}, %{}, :agent_42, 42).sender_id
      42

  """
  @spec from_tl(map(), entities(), term(), integer() | nil) :: t() | nil
  def from_tl(message, entities, client, self_id \\ nil)

  def from_tl(%{_: kind} = message, entities, client, self_id)
      when kind in [:message, :messageService] do
    chat_id = Telixir.Peer.from_tl(message.peer_id)
    outgoing? = Telixir.TL.flag?(message, :out) or chat_id == self_id
    sender_id = sender_id(message, chat_id, outgoing?, self_id)

    who = %__MODULE__{
      id: message.id,
      chat_id: chat_id,
      chat: entity(entities, chat_id),
      sender_id: sender_id,
      sender: sender_id && entity(entities, sender_id),
      text: if(kind == :message, do: message.message),
      outgoing?: outgoing?,
      pinned?: Telixir.TL.flag?(message, :pinned),
      client: client,
      raw: message
    }

    with_details(who, message)
  end

  def from_tl(%{_: :messageEmpty}, _entities, _client, _self_id), do: nil

  @doc """
  `entities` with its users and chats built once and indexed by id, for building many
  messages that came together (a page of history, an album): each `from_tl/4` then finds its
  chat and sender in a map, instead of searching the lists and building them again. The
  messages of a page share the built structs.

      entities = Telixir.Message.index_entities(%{users: page.users, chats: page.chats})
      Enum.map(page.messages, &Telixir.Message.from_tl(&1, entities, client))
  """
  @spec index_entities(entities()) :: %{
          required(:telixir_index) => map(),
          optional(atom()) => term()
        }
  def index_entities(%{telixir_index: %{}} = entities), do: entities

  def index_entities(entities) do
    users = Map.get(entities, :users, [])
    chats = Map.get(entities, :chats, [])
    people = for %{_: :user} = user <- users, into: %{}, do: {user.id, Telixir.User.from_tl(user)}

    index =
      for chat <- chats,
          built = Telixir.Chat.from_tl(chat),
          built != nil,
          into: people,
          do: {built.id, built}

    Map.put(entities, :telixir_index, index)
  end

  @doc ~S"""
  The bot command a message starts with, as `{command, arguments}`, or `nil`. The command
  is without its `/` and without the `@botname` Telegram adds in groups; the arguments are
  the rest of the text, trimmed (`""` for none):

      def handle_message(msg, state) do
        case Telixir.Message.command(msg) do
          {"start", payload} -> MyApp.Bot.start(msg, payload)
          {"offer", query} -> Telixir.reply(msg, MyApp.Offers.render(query))
          _other -> :ok
        end
      end

  ## Examples

      iex> Telixir.Message.command(%Telixir.Message{id: 1, chat_id: 7, text: "/offer 3 rooms "})
      {"offer", "3 rooms"}
      iex> Telixir.Message.command(%Telixir.Message{id: 1, chat_id: 7, text: "/start@listings_bot"})
      {"start", ""}
      iex> Telixir.Message.command(%Telixir.Message{id: 1, chat_id: 7, text: "50/50 split"})
      nil

  """
  @spec command(t()) :: {String.t(), String.t()} | nil
  def command(%__MODULE__{text: "/" <> rest}) do
    {head, arguments} = split_at(rest, [" ", "\n"])
    {name, _bot} = split_at(head, "@")
    if command_name?(name, 0), do: {name, String.trim(arguments)}
  end

  def command(%__MODULE__{}), do: nil

  @doc ~S"""
  Like `command/1`, for the bot `username`: `nil` also for a command addressed to another
  bot (`/start@other_bot`), as Telegram's apps write them in groups with several bots. The
  `@botname` is matched without regard to case; a command without one is always the bot's.
  `Telixir.Handler`'s `c:Telixir.Handler.handle_command/4` routes with it.

  ## Examples

      iex> msg = %Telixir.Message{id: 1, chat_id: -5, text: "/offer@Listings_Bot 3 rooms"}
      iex> Telixir.Message.command(msg, "listings_bot")
      {"offer", "3 rooms"}
      iex> Telixir.Message.command(msg, "other_bot")
      nil
      iex> Telixir.Message.command(%Telixir.Message{id: 1, chat_id: -5, text: "/help"}, "listings_bot")
      {"help", ""}

  """
  @spec command(t(), String.t() | nil) :: {String.t(), String.t()} | nil
  def command(%__MODULE__{text: "/" <> rest}, username) do
    {head, arguments} = split_at(rest, [" ", "\n"])
    {name, bot} = split_at(head, "@")
    if command_name?(name, 0) and to_bot?(bot, username), do: {name, String.trim(arguments)}
  end

  def command(%__MODULE__{}, _username), do: nil

  defp to_bot?("", _username), do: true

  defp to_bot?(bot, username) when is_binary(username),
    do: String.downcase(bot) == String.downcase(username)

  defp to_bot?(_bot, nil), do: false

  # Binary matching, not a regex: this runs on every message a bot gets (bench/small_items.exs).
  defp split_at(text, separators) do
    case :binary.match(text, separators) do
      {at, 1} -> {binary_part(text, 0, at), binary_part(text, at + 1, byte_size(text) - at - 1)}
      :nomatch -> {text, ""}
    end
  end

  # 1 to 32 of A-Z, a-z, 0-9 and _, as Telegram allows in command names.
  defp command_name?(<<char, rest::binary>>, length)
       when length < 32 and
              (char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char == ?_),
       do: command_name?(rest, length + 1)

  defp command_name?(<<>>, length), do: length > 0
  defp command_name?(_other, _length), do: false

  defp with_details(struct, message), do: MessageParts.put(struct, message)

  # In a private chat, Telegram often leaves `from_id` out: the sender is the other side, or
  # this account for its own messages.
  defp sender_id(%{from_id: %{} = from}, _chat_id, _outgoing?, _self_id),
    do: Telixir.Peer.from_tl(from)

  defp sender_id(_message, chat_id, false, _self_id) when chat_id > 0, do: chat_id
  defp sender_id(_message, chat_id, true, self_id) when chat_id > 0, do: self_id
  defp sender_id(_message, _chat_id, _outgoing?, _self_id), do: nil

  defp entity(%{telixir_index: index}, id), do: Map.get(index, id)

  defp entity(entities, id) when id > 0 do
    users = Map.get(entities, :users, [])

    case Enum.find(users, &match?(%{_: :user, id: ^id}, &1)) do
      nil -> nil
      user -> Telixir.User.from_tl(user)
    end
  end

  defp entity(entities, id) do
    {kind, raw_id} = Telixir.Peer.split_id(id)
    kinds = if kind == :chat, do: [:chat, :chatForbidden], else: [:channel, :channelForbidden]

    chats = Map.get(entities, :chats, [])

    case Enum.find(chats, &(&1.id == raw_id and &1._ in kinds)) do
      nil -> nil
      chat -> Telixir.Chat.from_tl(chat)
    end
  end
end
