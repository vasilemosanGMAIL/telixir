defmodule Telixir.Test.Fake.Telegram do
  @moduledoc """
  What `Telixir.Test.Fake` answers, as pure functions over its state: the account, the users and
  basic groups it knows, the account's message ids and `pts`, the messages in its chats, what
  the client sent, edited, deleted, pinned and answered, and which of those a test's
  assertions took.

  `handle/2` answers one API request. `compose/4` and `compose_album/4` make a user's messages
  and `release/2` the update that delivers one: a message gets its id when it's composed and
  its `pts` when it's released, so a test can deliver in any order without a gap for the
  client. `press/5` builds a button press. Like Telegram, it refuses an edit that changes nothing (`MESSAGE_NOT_MODIFIED`)
  and a second answer to one button press (`QUERY_ID_INVALID`). Chat ids are Bot API style:
  a user's id, a basic group's negative id, or a supergroup's (`Telixir.Test.Fake.Channels`).
  Members of groups are `Telixir.Test.Fake.Members`; their requests and the bot's command menus go
  through `Telixir.Test.Fake.Requests`. The member updates those make wait in `push`, which the
  server sends after the answer.
  """

  alias Telixir.Test.Fake.Channels
  alias Telixir.Test.Fake.Media
  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects
  alias Telixir.Test.Fake.Requests

  @first_user_id 1_000
  @first_media_id 5_000
  @first_group_id 500

  defstruct [
    :me,
    :port,
    users: %{},
    usernames: %{},
    groups: %{},
    titles: %{},
    pts: 0,
    last_id: 0,
    held: MapSet.new(),
    next_user: @first_user_id,
    next_group: @first_group_id,
    messages: %{},
    outbox: [],
    answers: [],
    deleted: [],
    pinned: MapSet.new(),
    query_id: 0,
    queries: %{},
    crashes: [],
    media: nil,
    taken: MapSet.new(),
    channels: nil,
    members: %{},
    qts: 0,
    push: [],
    invites: 0,
    commands: %{},
    contacts: %{},
    blocked: %{}
  ]

  @typedoc "A user as the fake keeps it."
  @type user :: %{
          id: integer(),
          access_hash: integer(),
          first_name: String.t(),
          username: String.t() | nil,
          bot?: boolean()
        }

  @typedoc "A basic group as the fake keeps it: `id` is TL's (positive)."
  @type group :: %{id: pos_integer(), title: String.t()}

  @typedoc "What the client did, oldest first: `{seq, :sent | :edited, tl_message}`."
  @type event :: {non_neg_integer(), :sent | :edited, map()}

  @typedoc """
  What a user sends: a text, a photo, a document by its file name, a contact or a location.
  """
  @type content ::
          String.t()
          | :photo
          | {:document, String.t()}
          | {:contact, String.t()}
          | {:location, float(), float()}

  @typedoc "The fake's state."
  @type t :: %__MODULE__{
          me: user(),
          port: :inet.port_number(),
          users: %{integer() => user()},
          usernames: %{String.t() => integer()},
          groups: %{pos_integer() => group()},
          titles: %{String.t() => pos_integer()},
          pts: non_neg_integer(),
          last_id: non_neg_integer(),
          held: MapSet.t(integer()),
          next_user: integer(),
          next_group: pos_integer(),
          messages: %{integer() => map()},
          outbox: [event()],
          answers: [map()],
          deleted: [integer()],
          pinned: MapSet.t(integer()),
          query_id: non_neg_integer(),
          queries: %{non_neg_integer() => integer()},
          crashes: [map()],
          media: Media.t(),
          taken: MapSet.t({atom(), non_neg_integer()}),
          channels: Channels.t(),
          members: %{integer() => %{integer() => Members.entry()}},
          qts: non_neg_integer(),
          push: [map()],
          invites: non_neg_integer(),
          commands: %{{term(), String.t()} => [map()]},
          contacts: %{integer() => true},
          blocked: %{integer() => true}
        }

  @typedoc "An answer: a TL object, a vector, `true`, an RPC error, or none."
  @type answer :: map() | [map()] | true | {:error, integer(), String.t()} | :no_answer

  @doc "A fake account `me` (a user map without `access_hash`) on a DC at `port`."
  @spec new(map(), :inet.port_number()) :: t()
  def new(me, port) do
    account = Map.merge(%{access_hash: 0, username: nil}, me)
    media = Media.new(@first_media_id)
    state = %__MODULE__{me: account, port: port, media: media, channels: Channels.new()}
    put_user(state, account)
  end

  @doc """
  The user that `peer` names: `"@username"` (made up the first time, with an id from 1000),
  an id it knows, or the account itself (`:me`). Raises `ArgumentError` for an unknown id.
  """
  @spec user(t(), String.t() | integer() | :me) :: {user(), t()}
  def user(state, :me), do: {state.me, state}

  def user(state, "@" <> name), do: user(state, name)

  def user(state, name) when is_binary(name) do
    case Map.fetch(state.usernames, String.downcase(name)) do
      {:ok, id} -> {Map.fetch!(state.users, id), state}
      :error -> new_user(state, name)
    end
  end

  def user(state, id) when is_integer(id) do
    case Map.fetch(state.users, id) do
      {:ok, user} ->
        {user, state}

      :error ->
        raise ArgumentError, "Telixir.Test.Fake knows no user #{id}: name one by @username"
    end
  end

  defp new_user(state, name) do
    id = state.next_user
    first_name = String.capitalize(name)
    user = %{id: id, access_hash: id * 7, first_name: first_name, username: name, bot?: false}
    {user, put_user(%{state | next_user: id + 1}, user)}
  end

  @doc "Adds a user (`id`, `first_name`, `username`, `bot?`); its access hash is made up."
  @spec put_user(t(), map()) :: t()
  def put_user(state, user) do
    full = Map.merge(%{access_hash: user.id * 7, username: nil, bot?: false}, user)
    users = Map.put(state.users, full.id, full)

    case full.username do
      nil ->
        %{state | users: users}

      name ->
        names = Map.put(state.usernames, String.downcase(name), full.id)
        %{state | users: users, usernames: names}
    end
  end

  @doc "A user's made-up phone number, in the format of Telegram's test numbers."
  @spec phone(user()) :: String.t()
  def phone(%{id: id}), do: "+99966#{id}"

  @doc """
  The basic group titled `title` (made up the first time, with an id from 500, the account
  in it), or the group of Bot API chat id `chat_id` (negative). Raises `ArgumentError` for
  an unknown id.
  """
  @spec group(t(), String.t() | neg_integer()) :: {group(), t()}
  def group(state, title) when is_binary(title) do
    case Map.fetch(state.titles, String.downcase(title)) do
      {:ok, id} -> {Map.fetch!(state.groups, id), state}
      :error -> new_group(state, title)
    end
  end

  def group(state, chat_id) when is_integer(chat_id) and chat_id < 0 do
    case Map.fetch(state.groups, -chat_id) do
      {:ok, group} ->
        {group, state}

      :error ->
        raise ArgumentError, "Telixir.Test.Fake knows no group #{chat_id}: name one by title"
    end
  end

  defp new_group(state, title) do
    id = state.next_group
    group = %{id: id, title: title}
    groups = Map.put(state.groups, id, group)
    titles = Map.put(state.titles, String.downcase(title), id)
    added = %{state | groups: groups, titles: titles, next_group: id + 1}
    {group, Members.open(added, -id)}
  end

  @doc """
  The supergroup titled `title` (made up the first time, with the account an admin in it),
  or the one of Bot API chat id `chat_id`. Raises `ArgumentError` for an unknown id.
  """
  @spec supergroup(t(), String.t() | integer()) :: {Channels.channel(), t()}
  def supergroup(state, title_or_id) do
    {channel, known} = Channels.supergroup(state, title_or_id)
    {channel, Members.open(known, Channels.chat_id(channel.id))}
  end

  @doc "Takes the updates that requests queued to push, oldest first."
  @spec take_push(t()) :: {[map()], t()}
  def take_push(state), do: {Enum.reverse(state.push), %{state | push: []}}

  @doc "The TL `user` of a fake user."
  @spec tl_user(t(), user()) :: map()
  def tl_user(state, user) do
    flagged = Map.put(user, :self?, user.id == state.me.id)
    Objects.user(flagged)
  end

  @doc "The users and chats (TL) that `messages` refer to: their senders and chats."
  @spec entities(t(), [map()]) :: %{users: [map()], chats: [map()]}
  def entities(state, messages) do
    peers = Enum.flat_map(messages, &[&1.peer_id, &1.from_id])
    unique = Enum.uniq(peers)
    users = for %{_: :peerUser, user_id: id} <- unique, do: tl_user(state, state.users[id])
    groups = for %{_: :peerChat, chat_id: id} <- unique, do: Objects.chat(state.groups[id])

    channels =
      for %{_: :peerChannel, channel_id: id} <- unique, do: Channels.tl_channel(state, id)

    %{users: users, chats: groups ++ channels}
  end

  @doc """
  A new message from `from` to the account, held until `release/2`, with `opts`: `:reply_to`
  (an id), `:chat_id` (a group's, Bot API style; default the private chat with `from`),
  `:caption` (for a photo or document) and `:grouped_id` (its album's). Returns the TL message
  and the new state.
  """
  @spec compose(t(), user(), content(), keyword()) :: {map(), t()}
  def compose(state, from, content, opts) do
    chat_id = opts[:chat_id] || from.id
    member = postable!(state, chat_id, from)
    {text, media, with_media} = content(member, from, content, opts[:caption] || "")
    {id, next} = new_id(with_media, chat_id)

    message =
      Objects.message(%{
        id: id,
        chat_id: chat_id,
        from_id: from.id,
        out?: false,
        text: text,
        media: media,
        reply_to: opts[:reply_to],
        grouped_id: opts[:grouped_id]
      })

    {message, put_message(%{next | held: MapSet.put(next.held, id)}, message)}
  end

  @doc """
  An album from `from`: a held message per `{content, caption}` of `items`, all with one
  `grouped_id`. Takes `compose/4`'s `:chat_id` and `:reply_to`.
  """
  @spec compose_album(t(), user(), [{content(), String.t() | nil}], keyword()) :: {[map()], t()}
  def compose_album(state, from, items, opts) do
    {grouped_id, _state} = new_id(state, opts[:chat_id] || from.id)

    Enum.map_reduce(items, state, fn {content, caption}, acc ->
      compose(acc, from, content, [caption: caption, grouped_id: grouped_id] ++ opts)
    end)
  end

  @doc """
  The updates that deliver held message `id`, as it is now (its sender may have edited it).
  Raises `ArgumentError` for a message that isn't held.
  """
  @spec release(t(), integer()) :: {map(), t()}
  def release(state, id) do
    unless MapSet.member?(state.held, id) do
      raise ArgumentError,
            "Telixir.Test.Fake.release/2: message #{id} isn't held: it was released already, " <>
              "deleted, or delivered without hold: true"
    end

    message = Map.fetch!(state.messages, id)
    {update, next} = new_update(%{state | held: MapSet.delete(state.held, id)}, message)
    %{users: users, chats: chats} = entities(next, [message])
    {Objects.updates([update], users, chats), next}
  end

  # A group's poster joins it first, unless they're banned or may not send there.
  defp postable!(state, chat_id, from) when chat_id < 0 do
    {%{title: title}, known} =
      if Channels.chat?(chat_id), do: supergroup(state, chat_id), else: group(state, chat_id)

    case Members.postable(known, chat_id, from.id) do
      {:ok, joined} ->
        joined

      {:error, what} ->
        raise ArgumentError, "Telixir.Test.Fake: #{name(from)} #{what} #{inspect(title)}"
    end
  end

  defp postable!(state, _user_id, _from), do: state

  defp name(%{username: name}) when is_binary(name), do: "@" <> name
  defp name(%{id: id}), do: "user #{id}"

  defp content(state, _from, text, _caption) when is_binary(text), do: {text, nil, state}

  defp content(state, _from, :photo, caption),
    do: made_up(state, caption, &Objects.photo(&1, 50_000))

  defp content(state, _from, {:document, file_name}, caption) when is_binary(file_name) do
    attributes = [%{_: :documentAttributeFilename, file_name: file_name}]
    made_up(state, caption, &Objects.document(&1, 10_000, Media.mime_type(file_name), attributes))
  end

  defp content(state, from, {:contact, phone}, _caption) when is_binary(phone),
    do: {"", Objects.contact(phone, from.first_name, from.id), state}

  defp content(state, _from, {:location, latitude, longitude}, _caption)
       when is_float(latitude) and is_float(longitude),
       do: {"", Objects.location(latitude, longitude), state}

  defp content(_state, _from, content, _caption) do
    raise ArgumentError,
          "Telixir.Test.Fake can't send #{inspect(content)}: give a text, :photo, " <>
            "{:document, file_name}, {:contact, phone} or {:location, latitude, longitude}"
  end

  defp made_up(state, caption, build) do
    {media, stored} = Media.put(state.media, build)
    {caption, media, %{state | media: stored}}
  end

  @doc """
  `from` presses a callback button with `data` under message `msg_id` of chat `chat_id`
  (Bot API style). The press waits for one answer.
  """
  @spec press(t(), user(), integer(), integer(), binary()) :: {map(), t()}
  def press(state, from, chat_id, msg_id, data) do
    query_id = state.query_id + 1

    update = %{
      _: :updateBotCallbackQuery,
      query_id: query_id,
      user_id: from.id,
      peer: Objects.peer(chat_id),
      msg_id: msg_id,
      chat_instance: abs(chat_id),
      data: data
    }

    updates = Objects.updates([update], [tl_user(state, from)])
    queries = Map.put(state.queries, query_id, from.id)
    {updates, %{state | query_id: query_id, queries: queries}}
  end

  @doc "Answers one API request."
  @spec handle(map(), t()) :: {answer(), t()}
  def handle(%{_: :"help.getConfig"}, state), do: {Objects.config(state.port), state}
  def handle(%{_: :"help.getAppConfig"}, state), do: {:no_answer, state}

  def handle(%{_: :"help.getNearestDc"}, state),
    do: {%{_: :nearestDc, country: "NL", this_dc: 2, nearest_dc: 2}, state}

  def handle(%{_: :"updates.getState"}, state), do: {Objects.state(state.pts, state.qts), state}
  def handle(%{_: :"updates.getDifference"}, state), do: {Objects.difference_empty(), state}
  def handle(%{_: :"users.getUsers", id: ids}, state), do: {users(state, ids), state}

  def handle(%{_: :"contacts.resolveUsername", username: name}, state) do
    case Map.fetch(state.usernames, String.downcase(name)) do
      {:ok, id} -> {resolved(state, id), state}
      :error -> {{:error, 400, "USERNAME_NOT_OCCUPIED"}, state}
    end
  end

  def handle(%{_: :"messages.sendMessage"} = request, state), do: sent(request, state)
  def handle(%{_: :"messages.sendMedia"} = request, state), do: sent_media(request, state)
  def handle(%{_: :"messages.sendMultiMedia"} = request, state), do: sent_album(request, state)
  def handle(%{_: :"messages.uploadMedia"} = request, state), do: uploaded(request, state)
  def handle(%{_: :"messages.editMessage"} = request, state), do: edited(request, state)
  def handle(%{_: :"messages.deleteMessages", id: ids}, state), do: deleted(ids, state)
  def handle(%{_: :"messages.getMessages", id: ids}, state), do: {found(state, ids), state}
  def handle(%{_: :"messages.updatePinnedMessage"} = request, state), do: pin(request, state)
  def handle(%{_: :"messages.setTyping"}, state), do: {true, state}

  def handle(%{_: name, file_id: id, file_part: part, bytes: bytes}, state)
      when name in [:"upload.saveFilePart", :"upload.saveBigFilePart"],
      do: {true, %{state | media: Media.save_part(state.media, id, part, bytes)}}

  def handle(%{_: :"messages.readHistory"}, state) do
    {pts, next} = next_pts(state)
    {Objects.affected(pts, 1), next}
  end

  def handle(%{_: :"messages.setBotCallbackAnswer"} = request, state), do: answer(request, state)

  def handle(%{_: :"channels.deleteMessages", channel: channel, id: ids}, state),
    do: deleted_in(channel.channel_id, ids, state)

  def handle(request, state), do: Requests.handle(request, state)

  defp resolved(state, id) do
    user = tl_user(state, state.users[id])
    Objects.resolved(user)
  end

  defp users(state, ids) do
    for input <- ids, user = input_user(state, input), user != nil, do: tl_user(state, user)
  end

  defp input_user(state, %{_: :inputUserSelf}), do: state.me
  defp input_user(state, %{_: :inputUser, user_id: id}), do: Map.get(state.users, id)
  defp input_user(_state, _other), do: nil

  # A supergroup answers with its update; private chats and basic groups with a short one.
  defp sent(request, state) do
    with {:ok, chat_id} <- chat_id(state, request.peer) do
      {id, next} = new_id(state, chat_id)
      message = outgoing(state, request, {id, chat_id}, %{text: request.message})
      recorded = record(put_message(next, message), :sent, message)

      if Channels.chat?(chat_id) do
        sent_updates([{request.random_id, message}], recorded)
      else
        {pts, moved} = next_pts(recorded)
        {Objects.short_sent(id, pts), moved}
      end
    end
  end

  defp sent_media(request, state) do
    with {:ok, chat_id} <- chat_id(state, request.peer),
         {:ok, media, stored} <- Media.message_media(state.media, request.media) do
      {id, next} = new_id(%{state | media: stored}, chat_id)
      message = outgoing(next, request, {id, chat_id}, %{text: request.message, media: media})

      sent_updates(
        [{request.random_id, message}],
        record(put_message(next, message), :sent, message)
      )
    else
      {:error, code, text} -> {{:error, code, text}, state}
      {_error, _state} = refused -> refused
    end
  end

  defp sent_album(%{multi_media: items} = request, state) do
    with {:ok, chat_id} <- chat_id(state, request.peer) do
      # Its first message's id: no other album has it.
      {grouped_id, _state} = new_id(state, chat_id)
      context = {request, chat_id, grouped_id}
      result = Enum.reduce_while(items, {[], state}, &album_item(&1, &2, context))
      album_answer(result)
    end
  end

  defp album_item(item, {sent, state}, {request, chat_id, grouped_id}) do
    case Media.message_media(state.media, item.media) do
      {:ok, media, stored} ->
        {id, next} = new_id(%{state | media: stored}, chat_id)
        fields = %{text: item.message, media: media, grouped_id: grouped_id}
        message = outgoing(next, Map.merge(request, item), {id, chat_id}, fields)
        recorded = record(put_message(next, message), :sent, message)
        {:cont, {[{item.random_id, message} | sent], recorded}}

      {:error, code, text} ->
        {:halt, {:error, code, text, state}}
    end
  end

  defp album_answer({:error, code, text, state}), do: {{:error, code, text}, state}
  defp album_answer({sent, state}), do: sent_updates(Enum.reverse(sent), state)

  defp sent_updates(sent, state) do
    {updates, next} =
      Enum.flat_map_reduce(sent, state, fn {random_id, message}, acc ->
        {update, moved} = new_update(acc, message)
        {[%{_: :updateMessageID, id: message.id, random_id: random_id}, update], moved}
      end)

    messages = for {_random_id, message} <- sent, do: message
    %{users: users, chats: chats} = entities(next, messages)
    {Objects.updates(updates, users, chats), next}
  end

  # A supergroup's messages have their own ids and pts. The others' ids follow the account's
  # pts, and move ahead of it only while messages are held.
  defp new_id(state, chat_id) do
    if Channels.chat?(chat_id) do
      Channels.next_message_id(state)
    else
      id = max(state.pts, state.last_id) + 1
      {id, %{state | last_id: id}}
    end
  end

  defp new_update(state, message) do
    chat_id = Objects.chat_id(message.peer_id)

    if Channels.chat?(chat_id) do
      Channels.message_update(state, :new, message, chat_id)
    else
      {pts, next} = next_pts(state)
      {%{_: :updateNewMessage, message: message, pts: pts, pts_count: 1}, next}
    end
  end

  defp edit_update(state, message) do
    chat_id = Objects.chat_id(message.peer_id)

    if Channels.chat?(chat_id) do
      Channels.message_update(state, :edit, message, chat_id)
    else
      {pts, next} = next_pts(state)
      {%{_: :updateEditMessage, message: message, pts: pts, pts_count: 1}, next}
    end
  end

  defp uploaded(%{media: input}, state) do
    case Media.message_media(state.media, input) do
      {:ok, media, stored} -> {media, %{state | media: stored}}
      {:error, code, text} -> {{:error, code, text}, state}
    end
  end

  defp outgoing(state, request, {id, chat_id}, fields) do
    reply_to = reply_to_id(Map.get(request, :reply_to))

    base = %{
      id: id,
      chat_id: chat_id,
      from_id: state.me.id,
      out?: true,
      reply_to: reply_to,
      reply_markup: Map.get(request, :reply_markup),
      entities: Map.get(request, :entities)
    }

    base
    |> Map.merge(fields)
    |> Objects.message()
  end

  defp reply_to_id(%{reply_to_msg_id: id}), do: id
  defp reply_to_id(_none), do: nil

  @doc "Edits a delivered message as its user, without recording it as a client action."
  @spec revise(t(), integer(), %{id: integer(), chat_id: integer()}, map()) :: {answer(), t()}
  def revise(state, actor, target, request) do
    case Map.fetch(state.messages, target.id) do
      {:ok, %{from_id: %{user_id: ^actor}} = message} when actor != state.me.id ->
        if Objects.chat_id(message.peer_id) == target.chat_id,
          do: edit(message, request, state, :incoming),
          else: {{:error, 400, "MESSAGE_ID_INVALID"}, state}

      {:ok, _other} ->
        {{:error, 403, "MESSAGE_AUTHOR_REQUIRED"}, state}

      :error ->
        {{:error, 400, "MESSAGE_ID_INVALID"}, state}
    end
  end

  defp edited(%{id: id} = request, state) do
    with {:ok, chat_id} <- chat_id(state, request.peer),
         {:ok, message} <- pinnable(state, id, chat_id) do
      edit_owned(message, request, state)
    end
  end

  defp edit_owned(%{from_id: %{user_id: author}} = message, request, state)
       when author == state.me.id,
       do: edit(message, request, state)

  defp edit_owned(_message, _request, state),
    do: {{:error, 403, "MESSAGE_AUTHOR_REQUIRED"}, state}

  # Like Telegram: the text stays unless a new one is given, buttons not sent again go, and
  # an edit that changes nothing is refused.
  defp edit(message, request, state, source \\ :client) do
    changed = %{
      message: Map.get(request, :message) || message.message,
      reply_markup: Map.get(request, :reply_markup),
      entities: edit_entities(message, request)
    }

    if Enum.all?(changed, fn {key, value} -> Map.get(message, key) == value end) do
      {{:error, 400, "MESSAGE_NOT_MODIFIED"}, state}
    else
      edited = Map.merge(message, Map.put(changed, :edit_date, message.date + 60))
      {update, next} = edit_update(state, edited)
      %{users: users, chats: chats} = entities(next, [edited])
      stored = put_message(next, edited)
      recorded = if source == :client, do: record(stored, :edited, edited), else: stored
      {Objects.updates([update], users, chats), recorded}
    end
  end

  defp edit_entities(message, request) do
    if is_binary(request[:message]),
      do: Map.get(request, :entities),
      else: Map.get(message, :entities)
  end

  defp deleted(ids, state) do
    count = length(ids)
    pts = state.pts + count
    {Objects.affected(pts, count), %{forget(state, ids) | pts: pts}}
  end

  defp deleted_in(channel_id, ids, state) do
    if Channels.known?(state, channel_id) do
      forgotten = forget(state, ids)
      Channels.delete(forgotten, channel_id, ids)
    else
      {{:error, 400, "CHANNEL_INVALID"}, state}
    end
  end

  defp forget(state, ids),
    do: %{
      state
      | messages: Map.drop(state.messages, ids),
        held: MapSet.difference(state.held, MapSet.new(ids)),
        deleted: Enum.reverse(ids, state.deleted)
    }

  defp found(state, ids) do
    messages =
      for %{id: id} <- ids do
        Map.get_lazy(state.messages, id, fn -> Objects.message_empty(id) end)
      end

    present = for %{_: :message} = message <- messages, do: message
    %{users: users, chats: chats} = entities(state, present)
    Objects.messages(messages, users, chats)
  end

  defp pin(%{id: id} = request, state) do
    unpin? = Map.get(request, :unpin) == true

    with {:ok, chat_id} <- chat_id(state, request.peer),
         {:ok, message} <- pinnable(state, id, chat_id) do
      {update, next} = pin_update(state, chat_id, id, not unpin?)
      {Objects.updates([update], []), set_pinned(next, message, not unpin?)}
    end
  end

  defp pin_update(state, chat_id, id, pinned?) do
    if Channels.chat?(chat_id) do
      Channels.pin_update(state, chat_id, id, pinned?)
    else
      {pts, next} = next_pts(state)

      update = %{
        _: :updatePinnedMessages,
        pinned: pinned?,
        peer: Objects.peer(chat_id),
        messages: [id],
        pts: pts,
        pts_count: 1
      }

      {update, next}
    end
  end

  defp set_pinned(state, message, pinned?) do
    # `out` and `pinned`, in schema order, are the only flags the fake sets.
    flags = for {name, set?} <- [out: :out in message.flags, pinned: pinned?], set?, do: name
    flagged = %{message | flags: flags}

    pinned =
      if pinned?,
        do: MapSet.put(state.pinned, message.id),
        else: MapSet.delete(state.pinned, message.id)

    %{put_message(state, flagged) | pinned: pinned}
  end

  defp pinnable(state, id, chat_id) do
    case Map.fetch(state.messages, id) do
      {:ok, %{peer_id: peer} = message} ->
        if Objects.chat_id(peer) == chat_id, do: {:ok, message}, else: invalid_id(state)

      :error ->
        invalid_id(state)
    end
  end

  defp invalid_id(state), do: {{:error, 400, "MESSAGE_ID_INVALID"}, state}

  # Each press takes one answer: a second one, or one for a press that never was, is refused.
  defp answer(%{query_id: query_id} = request, state) do
    case Map.pop(state.queries, query_id) do
      {nil, _queries} -> {{:error, 400, "QUERY_ID_INVALID"}, state}
      {from, queries} -> {true, answered(state, request, {query_id, from}, queries)}
    end
  end

  defp answered(state, request, {query_id, from}, queries) do
    answer = %{
      query_id: query_id,
      from: from,
      text: Map.get(request, :message),
      alert?: Map.get(request, :alert) == true,
      url: Map.get(request, :url)
    }

    %{state | answers: [answer | state.answers], queries: queries}
  end

  defp chat_id(state, %{_: :inputPeerSelf}), do: {:ok, state.me.id}

  defp chat_id(state, %{_: :inputPeerUser, user_id: id}) do
    if Map.has_key?(state.users, id), do: {:ok, id}, else: peer_invalid(state)
  end

  defp chat_id(state, %{_: :inputPeerChat, chat_id: id}) do
    if Map.has_key?(state.groups, id), do: {:ok, -id}, else: peer_invalid(state)
  end

  defp chat_id(state, %{_: :inputPeerChannel, channel_id: id}) do
    if Channels.known?(state, id), do: {:ok, Channels.chat_id(id)}, else: peer_invalid(state)
  end

  defp chat_id(state, _peer), do: peer_invalid(state)

  defp peer_invalid(state), do: {{:error, 400, "PEER_ID_INVALID"}, state}

  defp next_pts(state) do
    pts = state.pts + 1
    {pts, %{state | pts: pts}}
  end

  defp put_message(state, message),
    do: %{state | messages: Map.put(state.messages, message.id, message)}

  defp record(state, kind, message) do
    seq = length(state.outbox)
    %{state | outbox: [{seq, kind, message} | state.outbox]}
  end
end
