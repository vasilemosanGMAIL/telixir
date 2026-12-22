defmodule Telixir.Test.Fake.View do
  @moduledoc """
  What a test reads from a `Telixir.Test.Fake`, built in the test's process: users as `Telixir.User`,
  groups as `Telixir.Chat`, what the client sent and edited as `Telixir.Message`, and which of those
  an assertion took.
  `fake` is any map with the fake's `client` and `server`.
  """

  alias Telixir.Test.Fake.Objects
  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.Telegram

  @typedoc "A fake, as a map with its `client` and `server`."
  @type fake :: %{
          required(:client) => term(),
          required(:server) => pid(),
          optional(atom()) => term()
        }

  @typedoc "What the client did that a test can wait for."
  @type kind :: :sent | :edited

  @doc "The user `user` names (see `Telixir.Test.Fake.user/2`), as a `Telixir.User`."
  @spec user(fake(), term()) :: Telixir.User.t()
  def user(%{server: server}, user) do
    tl =
      Server.update(server, fn state ->
        {found, known} = Telegram.user(state, key(user))
        {Telegram.tl_user(known, found), [], known}
      end)

    tl
    |> Objects.full()
    |> Telixir.User.from_tl()
  end

  @doc "The basic group titled `title`, as a `Telixir.Chat` (made up the first time)."
  @spec group(fake(), String.t()) :: Telixir.Chat.t()
  def group(%{server: server}, title) do
    tl =
      Server.update(server, fn state ->
        {group, known} = Telegram.group(state, title)
        {Objects.chat(group), [], known}
      end)

    %Telixir.Chat{} =
      tl
      |> Objects.full()
      |> Telixir.Chat.from_tl()
  end

  @doc "The supergroup titled `title`, as a `Telixir.Chat` (made up the first time)."
  @spec supergroup(fake(), String.t()) :: Telixir.Chat.t()
  def supergroup(%{server: server}, title) do
    tl =
      Server.update(server, fn state ->
        {channel, known} = Telegram.supergroup(state, title)
        {Objects.channel(channel), [], known}
      end)

    %Telixir.Chat{} =
      tl
      |> Objects.full()
      |> Telixir.Chat.from_tl()
  end

  @doc """
  The id of a chat, Bot API style: the chat with a user (a `Telixir.User`, or what `user/2`
  takes), or a group (a `Telixir.Chat`, or `{:group, title}`).
  """
  @spec chat_id(fake(), term()) :: integer()
  def chat_id(_fake, %Telixir.User{id: id}), do: id
  def chat_id(_fake, %Telixir.Chat{id: id}), do: id
  def chat_id(fake, {:group, title}), do: group(fake, title).id
  def chat_id(fake, {:supergroup, title}), do: supergroup(fake, title).id
  def chat_id(fake, user), do: user(fake, user).id

  @doc "What `Telixir.Test.Fake.user/2` and `Telegram.user/2` take for `user`."
  @spec key(term()) :: term()
  def key(%Telixir.User{id: id}), do: id
  def key(user), do: user

  @doc "A TL message the fake built, as a `Telixir.Message` of the fake's client."
  @spec message(fake(), Telegram.t(), map()) :: Telixir.Message.t()
  def message(%{client: client}, state, raw) do
    %{users: users, chats: chats} = Telegram.entities(state, [raw])
    entities = %{users: Enum.map(users, &Objects.full/1), chats: Enum.map(chats, &Objects.full/1)}
    full = Objects.full(raw)
    %Telixir.Message{} = Telixir.Message.from_tl(full, entities, client, state.me.id)
  end

  @doc "The messages pinned in the account's chats, oldest first."
  @spec pinned(fake()) :: [Telixir.Message.t()]
  def pinned(fake) do
    state = Server.state(fake.server)
    ids = Enum.sort(state.pinned)
    for id <- ids, do: message(fake, state, state.messages[id])
  end

  @doc "The users in the account's `field` (`:contacts` or `:blocked`), by id."
  @spec users_in(fake(), :contacts | :blocked) :: [Telixir.User.t()]
  def users_in(fake, field) do
    state = Server.state(fake.server)
    set = if field == :contacts, do: state.contacts, else: state.blocked
    for {id, true} <- Enum.sort(set), do: user(fake, id)
  end

  @doc "The client's messages of `kind`, oldest first; in the chat with `opts[:to]` only."
  @spec events(fake(), kind(), keyword()) :: [Telixir.Message.t()]
  def events(fake, kind, opts) do
    opts = Keyword.validate!(opts, [:to])
    state = Server.state(fake.server)
    chat_id = opts[:to] && chat_id(fake, opts[:to])

    for {_seq, ^kind, raw} <- Enum.reverse(state.outbox),
        chat_id == nil or Objects.chat_id(raw.peer_id) == chat_id,
        do: message(fake, state, raw)
  end

  @doc "The client's messages of `kind` in `chat_id`'s chat that no assertion took."
  @spec untaken(fake(), kind(), integer()) :: [{non_neg_integer(), Telixir.Message.t()}]
  def untaken(fake, kind, chat_id) do
    state = Server.state(fake.server)

    for {seq, ^kind, raw} <- Enum.reverse(state.outbox),
        not MapSet.member?(state.taken, {kind, seq}),
        Objects.chat_id(raw.peer_id) == chat_id,
        do: {seq, message(fake, state, raw)}
  end

  @doc "The answers to button presses, oldest first, each with its index."
  @spec answers(fake()) :: [{map(), non_neg_integer()}]
  def answers(fake) do
    state = Server.state(fake.server)
    answers = Enum.reverse(state.answers)
    Enum.with_index(answers)
  end

  @doc "The handler crashes no assertion reported yet, oldest first, each with its index."
  @spec untaken_crashes(fake()) :: [{map(), non_neg_integer()}]
  def untaken_crashes(fake) do
    state = Server.state(fake.server)
    crashes = Enum.reverse(state.crashes)

    for {crash, index} <- Enum.with_index(crashes),
        not MapSet.member?(state.taken, {:crashes, index}),
        do: {crash, index}
  end

  @doc "Whether an assertion took event `seq` of `kind` (`:sent`, `:edited`, `:answers`)."
  @spec taken?(fake(), atom(), non_neg_integer()) :: boolean()
  def taken?(fake, kind, seq) do
    state = Server.state(fake.server)
    MapSet.member?(state.taken, {kind, seq})
  end

  @doc "Marks event `seq` of `kind` as taken by an assertion."
  @spec take(fake(), atom(), non_neg_integer()) :: :ok
  def take(fake, kind, seq) do
    Server.update(fake.server, fn state ->
      {:ok, [], %{state | taken: MapSet.put(state.taken, {kind, seq})}}
    end)
  end
end
