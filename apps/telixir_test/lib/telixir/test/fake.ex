defmodule Telixir.Test.Fake do
  # The testing facade: it starts the server and the client, and names the Telixir types its
  # functions take and return. Its work is in Telixir.Test.Fake.Setup, View and Assertions.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  A Telegram on your machine, for testing bots and handlers in CI: no network, no account,
  no API keys. Your `Telixir.Handler` modules run unchanged against a real `Telixir` client, which
  talks MTProto to a local fake server; the test plays the users.

      defmodule MyApp.BotTest do
        use ExUnit.Case, async: true

        test "offers homes, then saves the type" do
          fake = Telixir.Test.Fake.start(handlers: [MyApp.Bot])

          Telixir.Test.Fake.deliver(fake, "@ana", "/offer 3 rooms")
          offer = Telixir.Test.Fake.assert_sent(fake, "@ana", ~r/3 homes/)

          Telixir.Test.Fake.click(fake, offer, "House")
          Telixir.Test.Fake.assert_answered(fake, "Saved")
          Telixir.Test.Fake.assert_edited(fake, "@ana", "Type: house")
        end
      end

  `start/1` runs under the test's supervisor (`ExUnit.Callbacks.start_supervised!/2`): call
  it from a test or a `setup` block, and everything stops when the test ends. Each fake is
  its own account and server, so tests stay `async: true`.

  ## What it plays

    * **Users** are named `"@username"`: the first `deliver/4` from one makes the user up
      (first name from the username, an id from 1000, a made-up phone number), and the
      client learns them as it would from Telegram
    * **Groups** are named by title: basic groups (`group/2`) and supergroups
      (`supergroup/2`), with the account an admin in each. `deliver(fake, "@ana", "hi",
      chat: group)` posts in one, and the client can send there. A supergroup numbers its
      messages and updates apart, as Telegram does. Broadcast channels aren't faked
    * **Members:** `join/4` and `leave/3` push member updates (`handle_member/2`), and
      `member/3` shows what the client did: `Telixir.ban/4`, `Telixir.restrict/5`, `Telixir.promote/5`,
      `Telixir.kick/4`, `Telixir.stream_members/3`, `Telixir.get_member/4`, `Telixir.leave_chat/3` and
      `Telixir.create_invite_link/3` work on the fake's groups. A banned user, or one restricted
      from sending, can't post
    * **What users send:** text, a photo, a document, a contact or a location (`deliver/4`),
      albums (`deliver_album/4`), button presses, and the reply-keyboard buttons `click/4` taps
    * **The account** is a bot unless `me: [bot?: false]`; `Telixir.me/2` returns it. The menus
      it sets with `Telixir.set_commands/3` are kept by scope and language (`commands/2`).
      `Telixir.update_profile/2` and `Telixir.set_username/3` change it (a username someone else has
      is taken), and `Telixir.get_chat_info/3` reads users, the account (with its default menu)
      and supergroups (counting their members)
    * **A user account** (`me: [bot?: false]`) has contacts (`Telixir.add_contacts/3` finds a fake
      user by their phone, `+99966` and their id; `contacts/1`), blocks users (`blocked/1`),
      and searches chats by name and messages by text (`Telixir.search_chats/3`,
      `Telixir.search_messages/3`). A bot is refused these, as by Telegram
    * **Requests it answers:** sending (text, photos, documents and albums), editing,
      deleting, pinning and fetching messages (`Telixir.callback_message/2`), answering button
      presses, chat actions, marking read, resolving usernames, users and the updates state.
      Like Telegram, it refuses an edit that changes nothing
      (`{:error, %Telixir.Error{type: :message_not_modified}}`) and a second answer to one press
      (`:query_id_invalid`). Anything else returns
      `{:error, %Telixir.Error{message: "METHOD_NOT_FAKED"}}` and logs a warning naming the
      method: history, dialogs, reactions, forwarding, downloads and joining by link
      aren't faked yet

  ## Choosing what arrives first

  Messages reach the client as the test delivers them. To try another order, or to check what
  the bot does between two of them, deliver with `hold: true`: the message exists, with its id,
  but the client gets it only when the test calls `release/2`. A bot that takes an album's text
  from the first photo that arrives, say, fails this test every time, not now and then:

      [with_text, plain] =
        Telixir.Test.Fake.deliver_album(fake, "@ana", [:photo, :photo],
          caption: "3 rooms, 500 EUR",
          hold: true
        )

      Telixir.Test.Fake.release(fake, plain)
      Telixir.Test.Fake.release(fake, with_text)
      Telixir.Test.Fake.assert_sent(fake, "@ana", "Offer saved")
      Telixir.Test.Fake.refute_sent(fake, "@ana", ~r/no description/)

  ## Assertions

  `assert_sent/4`, `assert_edited/4` and `assert_answered/3` wait for what the client does
  (handlers run in their own processes), like `assert_receive`: each takes the first match
  not taken by an earlier assertion, and fails with what was sent instead. Text is matched
  by a string it contains (`""` for no text), a regex, or a function of the `Telixir.Message`, as in
  `Telixir.Test.Assertions` (see `Telixir.Test.Match`). They wake as soon
  as the fake changes, so a passing assertion costs no polling delay. `refute_sent/3`,
  `refute_sent/4` and `refute_answered/2` wait their whole `:timeout` (100 ms by default).

  **A handler that crashes fails the next assertion,** with the callback, the exception and
  its message, and the stack trace: handlers here run with `crash_details: true` (see
  `Telixir.Handler`), which is safe because the fake's data is made up. Without that, a test would
  only see "got nothing".

  ## Code that calls the client by name

  App code often names the client itself (`Telixir.send_message(MyApp.Bot, ...)`, a module
  attribute or config). Either start the fake under that name, `start(name: MyApp.Bot)`
  (one test at a time then: `async: false`, since the name is global), or read the name
  from config and set it per test, which keeps `async: true`:

      # lib/my_app/notifier.ex
      defp client, do: Application.get_env(:my_app, :telegram_client, MyApp.Bot)

      # test: pass it down instead, when the code takes it as an argument
      fake = Telixir.Test.Fake.start(handlers: [MyApp.Bot])
      MyApp.Notifier.notify(fake.client, "@ana", "Viewing confirmed")
      Telixir.Test.Fake.assert_sent(fake, "@ana", "Viewing confirmed")

  ## The same test, offline and live

  `Telixir.Test.Case` with `fake: [...]` runs a test written with `send!/3`, `assert_reply/3`,
  `click!/3` and friends against a fake; without `:fake`, the same test runs live against the
  real bot. See `Telixir.Test.Case`.
  """

  alias Telixir.Test.Fake.Assertions
  alias Telixir.Test.Fake.Commands
  alias Telixir.Test.Fake.Deliveries
  alias Telixir.Test.Fake.Groups
  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.Setup
  alias Telixir.Test.Fake.Telegram
  alias Telixir.Test.Fake.View

  @enforce_keys [:client, :server]
  defstruct [:client, :server]

  @typedoc "A running fake: `client` is the `Telixir` client's name, for any `Telixir` function."
  @type t :: %__MODULE__{client: term(), server: pid()}

  @typedoc "A user of the fake: `\"@username\"`, an id, or a `Telixir.User`."
  @type user :: String.t() | integer() | Telixir.User.t()

  @typedoc """
  A chat: a user's, or a group (a `Telixir.Chat` from `group/2` or `supergroup/2`, or
  `{:group, title}` or `{:supergroup, title}`).
  """
  @type chat :: user() | Telixir.Chat.t() | {:group, String.t()} | {:supergroup, String.t()}

  @typedoc "A group: a `Telixir.Chat` from `group/2` or `supergroup/2`, or `{:group, title}` or `{:supergroup, title}`."
  @type group :: Telixir.Chat.t() | {:group, String.t()} | {:supergroup, String.t()}

  @typedoc """
  What a user sends: a text, `:photo`, `{:document, file_name}`, `{:contact, phone}` or
  `{:location, latitude, longitude}`.
  """
  @type content :: Telegram.content()

  @typedoc """
  One message of an album: `:photo` or `{:document, file_name}`, or either with its own caption,
  `{:photo, caption: "The garden"}`.
  """
  @type album_item ::
          :photo | {:document, String.t()} | {:photo | {:document, String.t()}, keyword()}

  @typedoc "What a message must match: a string it contains, a regex, or a test."
  @type expected :: Telixir.Test.Match.pattern()

  @typedoc "A button under a message: its label, `{row, column}` or the `Telixir.Button`."
  @type button :: String.t() | {non_neg_integer(), non_neg_integer()} | Telixir.Button.t()

  @default_me %{id: 100, first_name: "Test bot", username: "test_bot", bot?: true}

  @doc """
  Starts a fake Telegram and a `Telixir` client logged in on it, under the test's supervisor.

  Options:

    * `:handlers` - `Telixir.Handler` modules to start for the client: a module, or
      `{module, options}` (`:client` is filled in)
    * `:users` - users that exist from the start, as `"@username"`: the account can then
      message them first (others are made up by `deliver/4`; an unknown username is
      `USERNAME_NOT_OCCUPIED`, as on Telegram)
    * `:me` - the account: `:id`, `:first_name`, `:username`, `:bot?` (default a bot,
      `@test_bot`, id 100)
    * `:name` - the client's name (default a unique one, in `fake.client`)
    * `:client` - more options for the `Telixir` client (see `Telixir.start_link/1`)
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    opts = Keyword.validate!(opts, handlers: [], me: [], users: [], name: nil, client: [])
    me = Map.merge(@default_me, Map.new(opts[:me]))
    name = opts[:name] || {__MODULE__, make_ref()}

    %{client: client, server: server} = Setup.start(me, name, opts[:client])
    fake = %__MODULE__{client: client, server: server}
    Enum.each(opts[:users], &View.user(fake, &1))
    for handler <- opts[:handlers], do: Setup.handler(handler, name)
    fake
  end

  @doc ~S"""
  A message from `from` to the account, as Telegram would push it: the client's handlers get
  it. Returns it as a `Telixir.Message`. `content` is a text, or (see `t:content/0`):

      Telixir.Test.Fake.deliver(fake, "@ana", "/start")
      Telixir.Test.Fake.deliver(fake, "@ana", :photo, caption: "The garden")
      Telixir.Test.Fake.deliver(fake, "@ana", {:document, "floor-plan.pdf"})
      Telixir.Test.Fake.deliver(fake, "@ana", {:contact, "+31600000000"})
      Telixir.Test.Fake.deliver(fake, "@ana", {:location, 52.37, 4.89})

  A photo or document is made up: the message carries a `Telixir.Photo` or `Telixir.Document`, which
  can't be downloaded. A contact or location arrives as a `Telixir.Contact` or `Telixir.Location`.

  Options:

    * `:chat` - a group to post in (see `t:group/0`), instead of the private chat with
      `from`. A user not in the group joins it first, quietly; one banned from it, or
      restricted from sending there, can't post (`ArgumentError`)
    * `:reply_to` - a message id or `Telixir.Message` it replies to
    * `:caption` - the caption of a photo or document
    * `:hold` - `true` keeps the message from the client until `release/2` (default `false`)
  """
  @spec deliver(t(), user(), content(), keyword()) :: Telixir.Message.t()
  def deliver(%__MODULE__{} = fake, from, content, opts \\ []),
    do: Deliveries.deliver(fake, from, content, opts)

  @doc ~S"""
  An album from `from`: 2 to 10 photos, or as many documents, each its own message, as Telegram
  sends them, with one `album_id`. Returns the messages, in the album's order.

      Telixir.Test.Fake.deliver_album(fake, "@ana", [:photo, :photo], caption: "3 rooms")

      Telixir.Test.Fake.deliver_album(fake, "@ana", [
        {:document, "ground.pdf"},
        {{:document, "first.pdf"}, caption: "The first floor"}
      ])

  Takes the options of `deliver/4`: `:caption` goes on the first message (unless it has its own),
  and with `hold: true` none arrives until `release/2`, so the test chooses the order.
  """
  @spec deliver_album(t(), user(), [album_item()], keyword()) :: [Telixir.Message.t()]
  def deliver_album(%__MODULE__{} = fake, from, items, opts \\ []) when is_list(items),
    do: Deliveries.album(fake, from, items, opts)

  @doc ~S"""
  Delivers messages held by `deliver/4` or `deliver_album/4` with `hold: true`: one, or a list in
  the order they should arrive, whatever the order they were sent in.

      [first, second] = Telixir.Test.Fake.deliver_album(fake, "@ana", [:photo, :photo], hold: true)
      Telixir.Test.Fake.release(fake, second)
      Telixir.Test.Fake.release(fake, first)

  Each keeps its id, and arrives as it is now: one edited while held (`edit/4`) has the new text.
  Raises `ArgumentError`, delivering none, if one isn't held any more or is another fake's.
  """
  @spec release(t(), Telixir.Message.t() | [Telixir.Message.t()]) :: :ok
  def release(%__MODULE__{} = fake, messages),
    do: Deliveries.release(fake, List.wrap(messages))

  @doc """
  Simulates the sender editing a message returned by `deliver/4`, including a media
  caption. Pushes an edit update to the client's handlers and returns the edited message.
  Refuses missing messages, unchanged content, and messages owned by another sender.

      sent = Telixir.Test.Fake.deliver(fake, "@ana", "Price: 500 EUR")
      {:ok, edited} = Telixir.Test.Fake.edit(fake, sent, "Price: 600 EUR")

  Takes the options of `Telixir.edit_message/3`, plus `:from` (default the message's sender).
  Unknown options raise as they do live. It does not count the user's edit as a bot edit
  for `assert_edited/4`.
  """
  @spec edit(t(), Telixir.Message.t(), String.t() | Telixir.Text.t() | nil, keyword()) ::
          {:ok, Telixir.Message.t()} | {:error, Telixir.Error.t()}
  defdelegate edit(fake, message, text, opts \\ []), to: Telixir.Test.Fake.Edits

  @doc ~S"""
  The basic group titled `title`, as a `Telixir.Chat`: made up the first time, with the account in
  it. Post in it with `deliver(fake, user, text, chat: group)`, and match what the client
  sends there with `assert_sent(fake, group, ...)`.

      group = Telixir.Test.Fake.group(fake, "Listings Amsterdam")
      Telixir.Test.Fake.deliver(fake, "@ana", "/offer 3 rooms", chat: group)
      Telixir.Test.Fake.assert_sent(fake, group, ~r/3 homes/)
  """
  @spec group(t(), String.t()) :: Telixir.Chat.t()
  def group(%__MODULE__{} = fake, title) when is_binary(title), do: View.group(fake, title)

  @doc ~S"""
  The supergroup titled `title`, as a `Telixir.Chat`: made up the first time, with the account an
  admin with every right in it, as a moderating bot is. Like `group/2`, post in it with
  `deliver/4`'s `chat:`; its messages and members work as a real supergroup's, so
  `Telixir.ban/4`, `Telixir.restrict/5`, `Telixir.promote/5`, `Telixir.stream_members/3` and the rest can be
  tested on it.

      group = Telixir.Test.Fake.supergroup(fake, "Listings Amsterdam")
      Telixir.Test.Fake.join(fake, "@spammer", group)
      Telixir.Test.Fake.deliver(fake, "@spammer", "cheap pills", chat: group)
      assert %Telixir.Member{status: :banned} = Telixir.Test.Fake.member(fake, group, "@spammer")
  """
  @spec supergroup(t(), String.t()) :: Telixir.Chat.t()
  def supergroup(%__MODULE__{} = fake, title) when is_binary(title),
    do: View.supergroup(fake, title)

  @doc """
  `user` joins `group`, as when they open an invite link (or are added, with `by:`); the
  client's handlers get it as a `Telixir.MemberUpdate` (`handle_member/2`), as Telegram pushes it
  to an admin bot. Returns the new `Telixir.Member`. Raises `ArgumentError` for a banned user.
  Option: `:by` - the user who adds them.
  """
  @spec join(t(), user(), group(), keyword()) :: Telixir.Member.t()
  def join(%__MODULE__{} = fake, user, group, opts \\ []) do
    opts = Keyword.validate!(opts, [:by])
    Groups.join(fake, user, View.chat_id(fake, group), opts[:by] || user)
  end

  @doc "`user` leaves `group`; the client's handlers get the `Telixir.MemberUpdate`."
  @spec leave(t(), user(), group()) :: :ok
  def leave(%__MODULE__{} = fake, user, group),
    do: Groups.leave(fake, user, View.chat_id(fake, group))

  @doc """
  `user`'s place in `group` as the fake keeps it, as a `Telixir.Member`, or `nil` when they aren't
  in it: for checking what the client did, such as a ban, a restriction or a promotion.
  """
  @spec member(t(), group(), user()) :: Telixir.Member.t() | nil
  def member(%__MODULE__{} = fake, group, user),
    do: Groups.member(fake, View.chat_id(fake, group), user)

  @doc ~S"""
  `from` taps `button` under `message` (one the client sent), as a Telegram app would:

    * a callback button (`Telixir.Button.callback/2`) is pressed: the bot's handlers get a
      `Telixir.Callback`, and the bot's answer comes back as a `Telixir.CallbackAnswer` (as
      `Telixir.click/3` returns it), or `nil` when there's none within `:timeout` ms (default
      1000). The answer isn't taken: `assert_answered/3` still finds it
    * a reply-keyboard button sends a message, which is returned: `Telixir.Button.text/1` its
      label, `request_phone/1` the user's contact (a `Telixir.Contact` with a made-up number, or
      `:phone`), `request_location/1` a `Telixir.Location` (`:location`, default central
      Amsterdam)

  Options: `:from` (default the user of a private chat; required in a group), `:phone`,
  `:location` (`{latitude, longitude}`), `:timeout`.

      %Telixir.CallbackAnswer{text: "Saved"} = Telixir.Test.Fake.click(fake, offer, "House")
      %Telixir.Message{media: %Telixir.Contact{}} = Telixir.Test.Fake.click(fake, ask, "Share my number")
  """
  @spec click(t(), Telixir.Message.t(), button(), keyword()) ::
          Telixir.CallbackAnswer.t() | Telixir.Message.t() | nil
  def click(%__MODULE__{} = fake, %Telixir.Message{} = message, button, opts \\ []) do
    opts =
      Keyword.validate!(opts, [:from, :phone, location: {52.3676, 4.9041}, timeout: 1_000])

    from = opts[:from] || clicker!(message)
    target = button!(message, button)

    case sends(target, opts) do
      {:press, data} -> press(fake, message, {from, data}, opts[:timeout])
      {:tap, content} -> tap(fake, message, from, content)
    end
  end

  # What tapping a button does: presses a callback, or sends a message.
  defp sends(%Telixir.Button{type: :callback, data: data}, _opts), do: {:press, data}
  defp sends(%Telixir.Button{type: :text, text: label}, _opts), do: {:tap, label}
  defp sends(%Telixir.Button{type: :request_phone}, opts), do: {:tap, {:contact, opts[:phone]}}
  defp sends(%Telixir.Button{type: :request_location}, opts), do: {:tap, location(opts)}
  defp sends(%Telixir.Button{} = button, _opts), do: unsupported!(button)

  defp clicker!(%Telixir.Message{chat_id: chat_id}) when chat_id > 0, do: chat_id

  defp clicker!(%Telixir.Message{}),
    do:
      raise(ArgumentError, "Telixir.Test.Fake.click/4: pass :from, the user who taps, in a group")

  defp button!(message, target) do
    case Telixir.Button.find(message.buttons, target) do
      %Telixir.Button{} = button ->
        button

      nil ->
        labels = Telixir.Button.labels(message.buttons)

        raise ArgumentError,
              "Telixir.Test.Fake.click/4: no button #{inspect(target)} under the message; it has " <>
                inspect(labels)
    end
  end

  @spec unsupported!(Telixir.Button.t()) :: no_return()
  defp unsupported!(%Telixir.Button{text: text, type: type}) do
    raise ArgumentError,
          "Telixir.Test.Fake.click/4: #{inspect(text)} is a #{type} button, which opens " <>
            "something outside the chat; the fake taps callback and reply-keyboard buttons"
  end

  defp press(fake, message, {from, data}, timeout) do
    query_id =
      Server.update(fake.server, fn state ->
        {user, known} = Telegram.user(state, View.key(from))
        {updates, next} = Telegram.press(known, user, message.chat_id, message.id, data)
        {next.query_id, [updates], next}
      end)

    Assertions.answer_to(fake, query_id, timeout)
  end

  # A reply keyboard sends what's tapped, as the user, in the chat it's in.
  defp tap(fake, message, from, {:contact, nil}) do
    user = user_of(fake, from)
    phone = Telegram.phone(user)
    tap(fake, message, from, {:contact, phone})
  end

  defp tap(fake, %Telixir.Message{chat_id: chat_id}, from, content) do
    chat = if chat_id < 0, do: %Telixir.Chat{id: chat_id, type: :group}
    deliver(fake, from, content, chat: chat)
  end

  defp user_of(fake, from) do
    Server.update(fake.server, fn state ->
      {user, known} = Telegram.user(state, View.key(from))
      {user, [], known}
    end)
  end

  defp location(opts) do
    {latitude, longitude} = opts[:location]
    {:location, latitude, longitude}
  end

  @doc ~S"""
  The bot's command menu that the client set (`Telixir.set_commands/3`) for exactly one scope and
  language, as `{command, description}` pairs, `[]` when there's none. Options: `:scope`
  (default `:default`; chats as `t:chat/0` names them, such as `{:chat, group}` or
  `{:chat_member, group, "@ana"}`) and `:lang` (default `""`).

      MyApp.Bot.setup_menu(fake.client)
      assert [{"start", _}, {"offer", _}] = Telixir.Test.Fake.commands(fake)
  """
  @spec commands(t(), keyword()) :: [{String.t(), String.t()}]
  def commands(%__MODULE__{} = fake, opts \\ []) do
    opts = Keyword.validate!(opts, scope: :default, lang: "")
    state = Server.state(fake.server)
    Commands.menu(state, scope(fake, opts[:scope]), opts[:lang])
  end

  defp scope(fake, {:chat, chat}), do: {:chat, View.chat_id(fake, chat)}
  defp scope(fake, {:chat_admins, chat}), do: {:chat_admins, View.chat_id(fake, chat)}

  defp scope(fake, {:chat_member, chat, user}),
    do: {:chat_member, View.chat_id(fake, chat), View.user(fake, user).id}

  defp scope(_fake, scope), do: scope

  @doc "The user that `user` names, as a `Telixir.User` (made up for a new `\"@username\"`)."
  @spec user(t(), user()) :: Telixir.User.t()
  def user(%__MODULE__{} = fake, user), do: View.user(fake, user)

  @doc "The account, as a `Telixir.User`."
  @spec me(t()) :: Telixir.User.t()
  def me(%__MODULE__{} = fake), do: View.user(fake, :me)

  @doc "The messages the client sent, oldest first; to one user's chat with `to:`."
  @spec sent(t(), keyword()) :: [Telixir.Message.t()]
  def sent(%__MODULE__{} = fake, opts \\ []), do: View.events(fake, :sent, opts)

  @doc "The messages the client edited, as edited, oldest first; in one chat with `to:`."
  @spec edits(t(), keyword()) :: [Telixir.Message.t()]
  def edits(%__MODULE__{} = fake, opts \\ []), do: View.events(fake, :edited, opts)

  @doc """
  The answers the client gave to button presses (`Telixir.answer/3`), oldest first:
  `%{query_id: id, text: text | nil, alert?: boolean, url: url | nil}`.
  """
  @spec answers(t()) :: [map()]
  def answers(%__MODULE__{} = fake), do: for({answer, _index} <- View.answers(fake), do: answer)

  @doc "The messages pinned in the account's chats (`Telixir.pin_message/2`), oldest first."
  @spec pinned(t()) :: [Telixir.Message.t()]
  def pinned(%__MODULE__{} = fake), do: View.pinned(fake)

  @doc "The account's contacts (`Telixir.add_contacts/3`), by id."
  @spec contacts(t()) :: [Telixir.User.t()]
  def contacts(%__MODULE__{} = fake), do: View.users_in(fake, :contacts)

  @doc "The users the account blocked (`Telixir.block/3`), by id."
  @spec blocked(t()) :: [Telixir.User.t()]
  def blocked(%__MODULE__{} = fake), do: View.users_in(fake, :blocked)

  @doc "The ids of the messages the client deleted, in order."
  @spec deleted(t()) :: [integer()]
  def deleted(%__MODULE__{} = fake) do
    state = Server.state(fake.server)
    Enum.reverse(state.deleted)
  end

  @doc ~S"""
  Waits for a message the client sends to `to` (a user's chat or a group, see `t:chat/0`)
  whose text is `expected` (see the moduledoc), and returns it; fails with what was sent
  there instead. A photo or document matches by its caption. Option: `:timeout` (ms,
  default 1000).

      offer = Telixir.Test.Fake.assert_sent(fake, "@ana", ~r/3 homes/)
      Telixir.Test.Fake.assert_sent(fake, "@ana", &match?([[_house, _flat]], &1.buttons))
  """
  @spec assert_sent(t(), chat(), expected(), keyword()) :: Telixir.Message.t()
  def assert_sent(%__MODULE__{} = fake, to, expected, opts \\ []),
    do: Assertions.assert_message(fake, :sent, {to, expected}, opts)

  @doc """
  Like `assert_sent/4`, for a message the client edits in `to`'s chat; returns it as edited.
  """
  @spec assert_edited(t(), chat(), expected(), keyword()) :: Telixir.Message.t()
  def assert_edited(%__MODULE__{} = fake, to, expected, opts \\ []),
    do: Assertions.assert_message(fake, :edited, {to, expected}, opts)

  @doc """
  Fails if the client sends anything to `to` within `:timeout` ms (default 100) that no
  assertion took. With a pattern instead of options, only a message that matches it fails: see
  `refute_sent/4`.
  """
  @spec refute_sent(t(), chat(), keyword() | expected()) :: :ok
  def refute_sent(fake, to, opts \\ [])

  def refute_sent(%__MODULE__{} = fake, to, opts) when is_list(opts),
    do: Assertions.refute_sent(fake, to, opts)

  def refute_sent(%__MODULE__{} = fake, to, pattern),
    do: Assertions.refute_sent(fake, to, pattern, [])

  @doc """
  Fails if the client sends `to` a message matching `pattern` (as in `assert_sent/4`) within
  `:timeout` ms (default 100), or sent one that no assertion took. Other messages are fine, and
  stay for the next assertions.

      Telixir.Test.Fake.assert_sent(fake, "@ana", "Offer saved")
      Telixir.Test.Fake.refute_sent(fake, "@ana", ~r/rejected/, timeout: 500)
  """
  @spec refute_sent(t(), chat(), expected(), keyword()) :: :ok
  def refute_sent(%__MODULE__{} = fake, to, pattern, opts),
    do: Assertions.refute_sent(fake, to, pattern, opts)

  @doc """
  Waits for the client to answer a button press (`Telixir.answer/3`) with `expected` text (a
  string it contains, a regex, or `nil` for an answer without text), and returns the answer. Options:
  `:from` (only presses by that user), `:timeout` (ms, default 1000).
  """
  @spec assert_answered(t(), String.t() | Regex.t() | nil, keyword()) :: map()
  def assert_answered(%__MODULE__{} = fake, expected, opts \\ []),
    do: Assertions.assert_answered(fake, expected, opts)

  @doc """
  Fails if the client answers a button press within `:timeout` ms (default 100) that no
  assertion took. Option: `:from` (only presses by that user).
  """
  @spec refute_answered(t(), keyword()) :: :ok
  def refute_answered(%__MODULE__{} = fake, opts \\ []),
    do: Assertions.refute_answered(fake, opts)
end
