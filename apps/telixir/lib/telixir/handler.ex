defmodule Telixir.Handler do
  # The behaviour names the type each of its callbacks gets (messages, deletions, button
  # presses) and starts the router: that's what the count measures.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc ~S"""
  Handles a client's updates as typed values, one chat at a time, in your supervision tree.

      defmodule MyApp.AgentInbox do
        use Telixir.Handler

        @impl Telixir.Handler
        def handle_message(%Telixir.Message{text: "/offer " <> query} = msg, _state),
          do: Telixir.reply(msg, MyApp.Offers.render(query))

        def handle_message(%Telixir.Message{} = msg, count) do
          MyApp.Leads.record(msg.chat_id, msg.sender, msg.text)
          {:state, (count || 0) + 1}
        end

        @impl Telixir.Handler
        def handle_edit(%Telixir.Message{} = msg, _state), do: MyApp.Leads.update(msg)
      end

      children = [
        {Telixir, name: :agent_42, ...},
        {MyApp.AgentInbox, client: :agent_42}
      ]

  ## Callbacks

  All are optional; updates without a callback are skipped before any work is done.

    * `c:handle_message/2` - a new message (`Telixir.Message`), in a private chat, group or channel
    * `c:handle_command/4` - a bot command for this bot (`/start`, `/offer@my_bot 3 rooms`),
      split into its name and arguments; other messages still go to `c:handle_message/2`
    * `c:handle_edit/2` - an edited message (`Telixir.Message`)
    * `c:handle_delete/2` - deleted messages (`Telixir.Deleted`), in the lane of their chat when
      it's known
    * `c:handle_callback/2` - a press of an inline callback button under one of a bot's
      messages (`Telixir.Callback`), in the lane of that message's chat
    * `c:handle_member/2` - someone joined, left, or was banned, restricted, promoted or
      demoted (`Telixir.MemberUpdate`), in the lane of that chat
    * `c:handle_update/3` - any other update, as the raw TL `Update` with the users and chats
      it refers to (read receipts, typing, ...)
    * `c:handle_limited/2` - a message or button press past its sender's `:rate_limit`
    * `c:init_chat/2` - the state a chat starts with; without it, the `:arg` option

  ## Return values

  A callback changes its chat's state only by returning `{:state, new_state}`. Anything else
  keeps the state, so the last call can be the return value: `Telixir.reply(msg, "Hi")` returns
  `{:ok, %Telixir.Message{}}`, and the state stays. A returned `{:error, %Telixir.Error{}}` also logs a
  warning with the error's type (not its message), so a failed send is seen.

  ## How it runs

  The handler is a process that subscribes to the client and gives each chat its own worker:
  a chat's updates run one after another, in the order Telegram sent them, and different
  chats run at the same time. Updates that aren't about a chat (`c:handle_update/3`) share one
  ordered lane, `:global`. `Telixir.Message` structs are built in the chat's worker, not in the
  client.

    * **State is per chat** and lives in its worker. A worker stops after `:idle_timeout`
      without updates, and its state goes with it: keep what must last (a dialogue's step, a
      lead) in your database.
    * **A callback that raises** is logged (the update type, the chat and the exception's
      name, never the content) and its update is skipped; the chat starts again from
      `c:init_chat/2` and goes on with the updates behind it.
    * **At most `:max_queue` updates wait per chat.** Beyond that, new updates for that chat
      are dropped with a warning (chat id and update type only), so a stuck chat can't use up
      memory. Hand slow work (emails, big writes) to a job queue.
    * **Your own messages are skipped** by default, whether sent from this client or from your
      other devices; Saved Messages count as yours. With `outgoing: true` or `:only` they all
      arrive, this client's own sends included.
    * **Messages a conversation takes are skipped**: while a `Telixir.conversation/4` is open in a
      chat of the same client, the other side's new messages go to it, not to the handler
      (unless it was opened with `handlers: :also`).

  ## Options

    * `:client` - the client's name (required)
    * `:arg` - the state each chat starts with, unless `c:init_chat/2` says otherwise
      (default `nil`)
    * `:outgoing` - `false` (default) skips your own messages and edits, `true` includes
      them, `:only` handles nothing else
    * `:max_queue` - updates that may wait per chat (default 10,000). It's high because
      catching up after downtime can bring thousands of messages of one busy group at once;
      each waiting update holds a few KB. Lower it to cap memory, and accept drops
    * `:max_chats` - chats with a worker at once (default `:infinity`). Past it, updates of a
      chat with no worker yet are skipped, with one warning until a worker stops: each new
      chat is a process and a queue, so a bot anyone can message caps its memory with this
      and `:max_queue`. Chats already running go on
    * `:idle_timeout` - ms without updates before a chat's worker stops (default 5 minutes),
      or `:infinity`
    * `:recent_messages` - how many recent messages of private chats and basic groups the
      handler remembers the chat of, so their deletions reach `c:handle_delete/2` with their
      chat: Telegram doesn't say it (default 1,000, about 100 KB; `0` turns it off). Only
      kept when the handler has `c:handle_delete/2`
    * `:rate_limit` - `{count, ms}`: at most `count` messages and button presses per sender
      in each `ms` window, counted per chat (`{3, 1_000}`: three a second). The rest go to
      `c:handle_limited/2`, or are skipped without it: a flooding user can't hold up a chat or
      run up your requests. Default `nil`, no limit. Your own messages count too, with
      `:outgoing`
    * `:crash_details` - `true` adds the exception's message to the crash log and to the
      `[:telixir, :handler, :exception]` event (`:message`). It can quote what the update held
      (a message's text, a phone number): only for tests and development, never with real
      users' data. Default `false`. `Telixir.Test.Fake` turns it on, since its data is made up.
      It also names the chat in log lines, which otherwise say "a chat": a private chat's
      id is a person's Telegram id, personal data under the GDPR
    * `:name` - a name for the handler process; `:id` - its child id (default
      `{module, client}`)

  Several handlers can follow the same client; each gets every update.
  """

  alias Telixir.Client.Handler.Router

  @typedoc "A chat's state: anything your callbacks return."
  @type state :: term()

  @typedoc """
  What callbacks return: `{:state, new_state}` changes the chat's state; the others keep it.
  `{:ok, _}` and `{:error, _}` are what `Telixir` functions return, so a callback can end with one.
  """
  @type result :: {:state, state()} | :ok | {:ok, term()} | {:error, Telixir.Error.t()}

  @doc "A new message, in a private chat, group or channel."
  @callback handle_message(Telixir.Message.t(), state()) :: result()

  @doc ~S"""
  A bot command for this bot, as `Telixir.Message.command/2` reads it: `command` without its `/`
  and `@botname`, `args` the rest of the text, trimmed (`""` for none). A command naming
  another bot (`/start@other_bot`, in a group with several bots) isn't one: it goes to
  `c:handle_message/2`, as does every other message. Without `c:handle_message/2`, those
  are skipped.

      @impl Telixir.Handler
      def handle_command("start", payload, msg, _state), do: MyApp.Bot.start(msg, payload)
      def handle_command("offer", query, msg, _state), do: Telixir.reply(msg, MyApp.Offers.render(query))
      def handle_command(_unknown, _args, msg, _state), do: Telixir.reply(msg, "Try /offer")

  Split `args` as the command needs: `String.split(args)` for words, or
  `OptionParser.split(args)` to keep quoted text together.
  """
  @callback handle_command(
              command :: String.t(),
              args :: String.t(),
              Telixir.Message.t(),
              state()
            ) ::
              result()

  @doc """
  A message (`Telixir.Message`) or button press (`Telixir.Callback`) past its sender's `:rate_limit`,
  instead of `c:handle_message/2`, `c:handle_command/4` or `c:handle_callback/2`: say once
  that they're going too fast, or answer the press. Without it, they're skipped.
  """
  @callback handle_limited(Telixir.Message.t() | Telixir.Callback.t(), state()) :: result()

  @doc "An edited message."
  @callback handle_edit(Telixir.Message.t(), state()) :: result()

  @doc """
  Messages deleted in one chat. It runs in that chat's lane, after the messages before it;
  in `:global` with `chat_id: nil` when the chat isn't known (see `Telixir.Deleted`).
  """
  @callback handle_delete(Telixir.Deleted.t(), state()) :: result()

  @doc ~S"""
  A press of an inline callback button (`Telixir.Button.callback/2`) under one of the bot's
  messages, in the lane of the message's chat. Answer it with `Telixir.answer/3`:

      def handle_callback(%Telixir.Callback{data: "type:" <> type} = callback, state) do
        Telixir.answer(callback, "Saved")
        Telixir.edit_message(callback, "Type: #{type}", buttons: [])
      end
  """
  @callback handle_callback(Telixir.Callback.t(), state()) :: result()

  @doc ~S"""
  Someone joined, left, was banned, restricted, promoted or demoted in a group or channel
  (`Telixir.MemberUpdate`), in that chat's lane:

      def handle_member(%Telixir.MemberUpdate{change: :joined, user: user} = update, _state),
        do: Telixir.send_message(update.client, update.chat_id, ~m"Welcome, #{user.first_name}!")

      def handle_member(_update, _state), do: :ok

  Bots get these for chats where they're admins; a user account, for some changes only (see
  `Telixir.MemberUpdate`).
  """
  @callback handle_member(Telixir.MemberUpdate.t(), state()) :: result()

  @doc """
  Any other update: the raw TL `Update`, and the users and chats it refers to
  (`%{users: [...], chats: [...]}`). They run in the `:global` lane.
  """
  @callback handle_update(update :: map(), entities :: map(), state()) :: result()

  @doc "The state chat `chat_id` (or `:global`) starts with; `arg` is the `:arg` option."
  @callback init_chat(chat_id :: integer() | :global, arg :: term()) :: state()

  @optional_callbacks handle_message: 2,
                      handle_command: 4,
                      handle_limited: 2,
                      handle_edit: 2,
                      handle_delete: 2,
                      handle_callback: 2,
                      handle_member: 2,
                      handle_update: 3,
                      init_chat: 2

  @options [
    :client,
    :arg,
    :outgoing,
    :max_queue,
    :max_chats,
    :idle_timeout,
    :recent_messages,
    :crash_details,
    :rate_limit,
    :name,
    :id
  ]

  defmacro __using__(_opts) do
    quote do
      @behaviour Telixir.Handler

      @doc "A child spec for `{#{inspect(__MODULE__)}, options}`; see `Telixir.Handler`."
      @spec child_spec(keyword()) :: Supervisor.child_spec()
      def child_spec(opts), do: Telixir.Handler.child_spec(__MODULE__, opts)

      @doc "Starts the handler; see `Telixir.Handler` for options."
      @spec start_link(keyword()) :: GenServer.on_start()
      def start_link(opts), do: Telixir.Handler.start_link(__MODULE__, opts)

      defoverridable child_spec: 1, start_link: 1
    end
  end

  @doc """
  The child spec of handler `module` with `opts`. Checks the options, raising `ArgumentError`
  for a missing, unknown or bad one.
  """
  @spec child_spec(module(), keyword()) :: Supervisor.child_spec()
  def child_spec(module, opts) do
    config = config!(module, opts)

    %{
      id: Keyword.get(opts, :id, {module, config.client}),
      start: {Router, :start_link, [config]}
    }
  end

  @doc "Starts handler `module` linked to the caller; see the options above."
  @spec start_link(module(), keyword()) :: GenServer.on_start()
  def start_link(module, opts) do
    config = config!(module, opts)
    Router.start_link(config)
  end

  defp config!(module, opts) do
    opts = Keyword.validate!(opts, @options)
    unless Keyword.has_key?(opts, :client), do: raise(ArgumentError, "missing option :client")
    Enum.each(opts, &check!/1)

    %{
      module: module,
      client: opts[:client],
      arg: opts[:arg],
      outgoing: Keyword.get(opts, :outgoing, false),
      max_queue: Keyword.get(opts, :max_queue, 10_000),
      max_chats: Keyword.get(opts, :max_chats, :infinity),
      idle_timeout: Keyword.get(opts, :idle_timeout, 300_000),
      recent_messages: Keyword.get(opts, :recent_messages, 1_000),
      crash_details: Keyword.get(opts, :crash_details, false),
      rate_limit: opts[:rate_limit],
      wants: wants(module),
      name: opts[:name]
    }
  end

  # The callbacks `module` has: updates without one are skipped before any work.
  defp wants(module) do
    Code.ensure_loaded!(module)

    %{
      message:
        function_exported?(module, :handle_message, 2) or
          function_exported?(module, :handle_command, 4),
      handle_message: function_exported?(module, :handle_message, 2),
      command: function_exported?(module, :handle_command, 4),
      limited: function_exported?(module, :handle_limited, 2),
      edit: function_exported?(module, :handle_edit, 2),
      delete: function_exported?(module, :handle_delete, 2),
      callback: function_exported?(module, :handle_callback, 2),
      member: function_exported?(module, :handle_member, 2),
      other: function_exported?(module, :handle_update, 3)
    }
  end

  defp check!({:outgoing, value}) when value in [true, false, :only], do: :ok
  defp check!({:max_queue, value}) when is_integer(value) and value > 0, do: :ok
  defp check!({:max_chats, :infinity}), do: :ok
  defp check!({:max_chats, value}) when is_integer(value) and value > 0, do: :ok
  defp check!({:idle_timeout, :infinity}), do: :ok
  defp check!({:idle_timeout, value}) when is_integer(value) and value > 0, do: :ok
  defp check!({:recent_messages, value}) when is_integer(value) and value >= 0, do: :ok
  defp check!({:crash_details, value}) when is_boolean(value), do: :ok
  defp check!({:rate_limit, nil}), do: :ok

  defp check!({:rate_limit, {count, ms}})
       when is_integer(count) and count > 0 and is_integer(ms) and ms > 0,
       do: :ok

  defp check!({key, _value}) when key in [:client, :arg, :name, :id], do: :ok

  defp check!({key, _value}) do
    raise ArgumentError, "invalid #{inspect(key)} for Telixir.Handler: #{expected(key)}"
  end

  defp expected(:outgoing), do: "expected true, false or :only"
  defp expected(:max_queue), do: "expected a positive integer"
  defp expected(:max_chats), do: "expected a positive integer or :infinity"
  defp expected(:idle_timeout), do: "expected a positive integer (ms) or :infinity"
  defp expected(:recent_messages), do: "expected a non-negative integer"
  defp expected(:crash_details), do: "expected true or false"
  defp expected(:rate_limit), do: "expected {count, ms}, two positive integers, or nil"
end
