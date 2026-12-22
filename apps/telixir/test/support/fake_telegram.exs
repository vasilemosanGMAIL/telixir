defmodule FakeTelegram do
  @moduledoc """
  A scripted Telegram for `Telixir` tests, on top of `Telixir.MTProto.FakeDC`: it answers `help.getConfig`,
  the login methods, `users.getUsers`, 2FA and logout, keeping its state in an `Agent`.

  Login code: `"22222"`. Options of `start/1`:

    * `:accounts` - phone => `%{id:, password: nil | string}`
    * `:new_algo` - the `new_algo` of `account.password`, instead of Telegram's (to test an
      unknown algorithm or unsafe parameters)
    * `:srp_b` - the `srp_B` of `account.password`, instead of a real challenge (to test an
      unsafe one)
    * `:bot_tokens` - bot token => `%{id:, username:}`, for `auth.importBotAuthorization`
    * `:migrate` - phone => DC id to answer `auth.sendCode` with `PHONE_MIGRATE_X`, or bot
      token => DC id to answer `auth.importBotAuthorization` with `USER_MIGRATE_X`
    * `:sent_code` - phone => the `auth.SentCode` object to answer `auth.sendCode` with
    * `:token_expires` - seconds a QR login token lives (default 30)
    * `:qr_migrate` - a DC id: once a QR token is accepted, answer `auth.exportLoginToken`
      with `auth.loginTokenMigrateTo` that DC

  QR login: `accept_login_token/3` plays the user scanning the code with their account.

  Updates: `updates.getState` answers with `:updates_state` (default all 0) and
  `updates.getDifference` with the results queued by `script_difference/2` (then
  `updates.differenceEmpty`), `updates.getChannelDifference` with those queued by
  `script_channel_difference/2`; `push_updates/2` sends an `Updates` object to the client.
    * `:dc` - this DC's id (default 2); `:other_dcs` - `[{id, port}]` listed in the config,
      and `:config` - other fields of it

  Peers: `:directory` lists the TL `user`, `chat` and `channel` objects the server knows
  (`directory_user/2`, `directory_channel/2` build them). `contacts.resolveUsername`,
  `contacts.resolvePhone`, `users.getUsers`, `messages.getChats` and `channels.getChannels`
  answer from it, and `messages.sendMessage` checks the access hash it's given: a private
  chat or basic group gets `updateShortSentMessage`, a channel the whole `updates` with
  `updateMessageID`. `sent/1` lists the `messages.sendMessage` requests received, failed ones (`fail/3`)
  included.

  Deletions (`messages.deleteMessages`, `channels.deleteMessages`) delete every id they're
  given: the account's (or the channel's) pts moves by their count, and `deleted/1` lists the
  requests.

  Files: `FakeTelegram.Files` (test/support/fake_files.exs) answers logins carried to another
  DC and `upload.getFile`, from the `:files`, `:references` and `:migrate_files` options, and
  plays a CDN DC and the file DC that redirects to it (`:cdn_files`, `:cdn_dcs`, ...).
  History: `FakeTelegram.History` (test/support/fake_history.exs) answers history, search,
  dialogs and messages by id, from `:history`, `:page_cap`, `:pinned`, `:archived`,
  `:missing_tops` and `:stored_messages`. `imports/1` counts imported logins, and
  `forget_login/1` signs the account out of this DC, as a new auth key would.
  Message actions: `FakeTelegram.Actions` (test/support/fake_actions.exs) answers forwards,
  pins, reactions, chat actions and reading, and `actions/2` lists those requests.

  `help.getAppConfig` is never answered (for timeout tests).
  """

  alias FakeTelegram.SRPServer
  alias Telixir.MTProto.FakeDC
  alias Telixir.TL.Api
  alias Telixir.TL.Binary
  alias Telixir.TL.Defaults

  # Answered by FakeTelegram.Media (test/support/fake_media.exs, loaded after this file:
  # it calls back into this module).
  @compile {:no_warn_undefined,
            [
              FakeTelegram.Media,
              FakeTelegram.Files,
              FakeTelegram.History,
              FakeTelegram.Actions,
              FakeTelegram.Members
            ]}
  @media_methods [
    :"upload.saveFilePart",
    :"upload.saveBigFilePart",
    :"messages.uploadMedia",
    :"messages.sendMedia",
    :"messages.sendMultiMedia",
    :"messages.editMessage",
    :"messages.getBotCallbackAnswer"
  ]

  @file_methods [
    :"auth.exportAuthorization",
    :"auth.importAuthorization",
    :"upload.getFile",
    :"upload.getCdnFile",
    :"upload.getCdnFileHashes",
    :"upload.reuploadCdnFile",
    :"help.getCdnConfig"
  ]

  @history_methods [
    :"messages.getHistory",
    :"messages.search",
    :"messages.getDialogs",
    :"messages.getMessages",
    :"channels.getMessages"
  ]

  @action_methods [
    :"messages.forwardMessages",
    :"messages.updatePinnedMessage",
    :"messages.sendReaction",
    :"messages.setTyping",
    :"messages.setBotCallbackAnswer",
    :"messages.readHistory",
    :"channels.readHistory"
  ]

  @member_methods [
    :"channels.getParticipants",
    :"channels.getParticipant",
    :"messages.getFullChat",
    :"channels.editBanned",
    :"channels.editAdmin",
    :"messages.deleteChatUser",
    :"messages.editChatAdmin",
    :"channels.joinChannel",
    :"channels.leaveChannel",
    :"messages.importChatInvite",
    :"messages.exportChatInvite"
  ]

  @code "22222"

  @doc "Starts a fake DC answering as Telegram. Returns `%{port:, state:}`."
  @spec start(keyword()) :: %{port: :inet.port_number(), state: pid()}
  def start(opts \\ []) do
    {:ok, state} = Agent.start_link(fn -> initial(opts) end)
    dc = FakeDC.start(nil, fn message, _conn -> respond(state, message) end)
    Agent.update(state, &%{&1 | fake_dc: dc})
    %{port: dc.port, state: state}
  end

  defp initial(opts) do
    accounts =
      opts
      |> Keyword.get(:accounts, %{})
      |> Map.new(&SRPServer.with_verifier/1)

    base = %{
      dc: Keyword.get(opts, :dc, 2),
      other_dcs: Keyword.get(opts, :other_dcs, []),
      config: Keyword.get(opts, :config, []),
      accounts: accounts,
      bot_tokens: Keyword.get(opts, :bot_tokens, %{}),
      migrate: Keyword.get(opts, :migrate, %{}),
      sent_code: Keyword.get(opts, :sent_code, %{}),
      token_expires: Keyword.get(opts, :token_expires, 30),
      qr_migrate: Keyword.get(opts, :qr_migrate),
      accepted_token: nil,
      updates_state: Keyword.get(opts, :updates_state, %{pts: 0, qts: 0, seq: 0, date: 0}),
      differences: [],
      channel_differences: [],
      directory: Keyword.get(opts, :directory, []),
      sent: [],
      deleted: [],
      channel_pts: %{},
      fake_dc: nil,
      errors: %{},
      srp: nil,
      signed_in: nil,
      calls: [],
      requests: [],
      uploads: %{},
      stored: %{},
      callback_answers: Keyword.get(opts, :callback_answers, %{}),
      files: Keyword.get(opts, :files, %{}),
      references: Keyword.get(opts, :references, %{}),
      migrate_files: Keyword.get(opts, :migrate_files, %{}),
      stored_messages: Keyword.get(opts, :stored_messages, %{}),
      history: Keyword.get(opts, :history, %{}),
      pinned: Keyword.get(opts, :pinned, []),
      new_algo: Keyword.get(opts, :new_algo),
      forced_srp_b: Keyword.get(opts, :srp_b),
      archived: Keyword.get(opts, :archived, []),
      missing_tops: Keyword.get(opts, :missing_tops, []),
      page_cap: Keyword.get(opts, :page_cap),
      imports: 0,
      actions: [],
      bots: Keyword.get(opts, :bots, %{})
    }

    Map.merge(base, other_options(opts))
  end

  defp other_options(opts) do
    cdn = cdn_options(opts)
    Map.merge(cdn, member_options(opts))
  end

  # FakeTelegram.Members reads these.
  defp member_options(opts),
    do: %{members: Keyword.get(opts, :members, %{}), invites: Keyword.get(opts, :invites, %{})}

  # FakeTelegram.Files reads these (a CDN DC, and the file DC that redirects to it).
  defp cdn_options(opts) do
    %{
      cdn_dcs: Keyword.get(opts, :cdn_dcs, []),
      cdn_files: Keyword.get(opts, :cdn_files, %{}),
      cdn_keys: Keyword.get(opts, :cdn_keys),
      cdn_reuploads: Keyword.get(opts, :cdn_reuploads, 0),
      cdn_tamper: Keyword.get(opts, :cdn_tamper, [])
    }
  end

  @doc "A TL `user` for `:directory`."
  @spec directory_user(integer(), keyword()) :: map()
  def directory_user(id, fields \\ []) do
    defaults = [id: id, access_hash: id * 10, first_name: "User #{id}"]
    Defaults.object(:user, Keyword.merge(defaults, fields))
  end

  @doc "A TL `channel` for `:directory` (a broadcast channel unless `megagroup: true`)."
  @spec directory_channel(integer(), keyword()) :: map()
  def directory_channel(id, fields \\ []) do
    defaults = [id: id, access_hash: id * 10, title: "Channel #{id}", broadcast: true]
    Defaults.object(:channel, Keyword.merge(defaults, fields))
  end

  @doc "The `messages.sendMessage` requests received, oldest first."
  @spec sent(%{state: pid()}) :: [map()]
  def sent(%{state: state}), do: Agent.get(state, &Enum.reverse(&1.sent))

  @doc "Changes fields of the config the server answers with from now on."
  @spec put_config(%{state: pid()}, keyword()) :: :ok
  def put_config(%{state: state}, fields), do: Agent.update(state, &%{&1 | config: fields})

  @doc "Every request received, as `{method, request}`, oldest first."
  @spec requests(%{state: pid()}) :: [{atom(), map()}]
  def requests(%{state: state}), do: Agent.get(state, &Enum.reverse(&1.requests))

  @doc "The deletion requests received, oldest first."
  @spec deleted(%{state: pid()}) :: [map()]
  def deleted(%{state: state}), do: Agent.get(state, &Enum.reverse(&1.deleted))

  @doc "Sends the client an `Updates` object, as the server pushes them."
  @spec push_updates(%{state: pid()}, map()) :: :ok
  def push_updates(%{state: state}, updates) do
    fake_dc = Agent.get(state, & &1.fake_dc)
    :ok = FakeDC.push(fake_dc, FakeDC.encode(updates))
  end

  @doc """
  Pushes a new message from user `from` to the logged-in account, with the next pts as its
  id (as `messages.sendMessage` numbers ours). Options: `reply_to` (an id), `edit: id` to
  push an edit of message `id` instead, `out: true` for one of ours (typed on another
  device), `reply_markup` (a TL `ReplyMarkup`: a bot's buttons). Returns the message id.
  """
  @spec incoming(%{state: pid()}, integer(), String.t(), keyword()) :: integer()
  def incoming(%{state: state} = fake, from, text, opts \\ []) do
    pts = next_pts(state)
    id = Keyword.get(opts, :edit, pts)
    reply = if to = opts[:reply_to], do: %{_: :messageReplyHeader, reply_to_msg_id: to}

    message =
      Defaults.object(:message,
        id: id,
        peer_id: %{_: :peerUser, user_id: from},
        message: text,
        date: 1_700_000_000,
        reply_to: reply,
        out: Keyword.get(opts, :out, false),
        reply_markup: opts[:reply_markup]
      )

    name = if opts[:edit], do: :updateEditMessage, else: :updateNewMessage
    push_one(fake, %{_: name, message: message, pts: pts, pts_count: 1})
    id
  end

  @doc "Pushes that user `peer` has read our messages up to `max_id`."
  @spec read_outbox(%{state: pid()}, integer(), integer()) :: :ok
  def read_outbox(%{state: state} = fake, peer, max_id) do
    pts = next_pts(state)
    update = %{_: :updateReadHistoryOutbox, peer: %{_: :peerUser, user_id: peer}, max_id: max_id}
    push_one(fake, Map.merge(update, %{pts: pts, pts_count: 1}))
  end

  defp push_one(fake, update) do
    push_updates(fake, %{_: :updates, updates: [update], users: [], chats: [], date: 0, seq: 0})
  end

  @doc "The next pts of the account (message ids follow it too), for `FakeTelegram.Media`."
  @spec next_pts(pid()) :: pos_integer()
  def next_pts(state) do
    Agent.get_and_update(state, fn fake ->
      next = fake.updates_state.pts + 1
      {next, put_in(fake.updates_state.pts, next)}
    end)
  end

  @doc """
  Queues results for the next `updates.getChannelDifference` calls, in order (then
  `updates.channelDifferenceEmpty` at the requested `pts`). Errors go through `fail/3`.
  """
  @spec script_channel_difference(%{state: pid()}, [map()]) :: :ok
  def script_channel_difference(%{state: state}, results),
    do: Agent.update(state, &%{&1 | channel_differences: &1.channel_differences ++ results})

  @doc "Queues results for the next `updates.getDifference` calls, in order."
  @spec script_difference(%{state: pid()}, [map()]) :: :ok
  def script_difference(%{state: state}, results),
    do: Agent.update(state, &%{&1 | differences: &1.differences ++ results})

  @doc """
  Plays the user scanning the QR login code with `phone`'s account: the next
  `auth.exportLoginToken` (or `auth.importLoginToken`) logs in. Unless `push: false`, also
  sends the client `updateLoginToken`, as Telegram does.
  """
  @spec accept_login_token(%{state: pid()}, String.t(), keyword()) :: :ok
  def accept_login_token(%{state: state}, phone, opts \\ []) do
    Agent.update(state, &%{&1 | accepted_token: phone})

    if Keyword.get(opts, :push, true) do
      update = FakeDC.encode(%{_: :updateShort, update: %{_: :updateLoginToken}, date: 0})
      fake_dc = Agent.get(state, & &1.fake_dc)
      :ok = FakeDC.push(fake_dc, update)
    end

    :ok
  end

  @doc "Names of the methods called so far, oldest first."
  @spec calls(pid()) :: [atom()]
  def calls(state) do
    state
    |> Agent.get(& &1.calls)
    |> Enum.reverse()
  end

  @doc """
  The action requests received (`FakeTelegram.Actions`), oldest first, failed ones (`fail/3`)
  included; only those of `method` when given.
  """
  @spec actions(%{state: pid()}, atom() | nil) :: [map()]
  def actions(%{state: state}, method \\ nil) do
    all = Agent.get(state, &Enum.reverse(&1.actions))
    if method, do: Enum.filter(all, &(&1._ == method)), else: all
  end

  @doc "How many logins were imported on this DC (`auth.importAuthorization`)."
  @spec imports(%{state: pid()}) :: non_neg_integer()
  def imports(%{state: state}), do: Agent.get(state, & &1.imports)

  @doc "Signs the account out of this DC, as a new auth key would: its login must be imported again."
  @spec forget_login(%{state: pid()}) :: :ok
  def forget_login(%{state: state}), do: Agent.update(state, &%{&1 | signed_in: nil})

  @doc """
  Makes the next calls of `method` fail with `{code, message}` errors, or with
  `{:transport, code}`: a transport error such as -404 (sent as is, then the connection closes).
  `{:answer, object}` answers with that TL object instead, for answers Telegram shouldn't give.
  `:no_answer` drops the answer. `{:hold, owner, ref}` reports `{:held, ref, server_pid}`
  to `owner` and answers normally only after `{:release, ref}`, for deadline tests.
  """
  @spec fail(pid(), atom(), [
          {integer(), String.t()}
          | {:transport, integer()}
          | {:answer, map()}
          | :no_answer
          | {:hold, pid(), reference()}
        ]) :: :ok
  def fail(state, method, errors),
    do: Agent.update(state, &put_in(&1, [:errors, method], errors))

  @doc "The 2FA password state of `phone`: `nil`, the initial password, or `:set`."
  @spec password(pid(), String.t()) :: String.t() | :set | nil
  def password(state, phone), do: Agent.get(state, &get_in(&1, [:accounts, phone, :password]))

  @doc """
  Lets a scripted bot of `:bots` (user id => `fn event -> [{text, incoming_opts}] end`)
  answer what the account just did in its chat: `{:message, text}`, `{:media, caption}`,
  `{:album, count}` or `{:callback, data}`. Its answers are pushed with `incoming/4`, a
  moment after Telegram's own answer, as a bot's would be.
  """
  @spec react(pid(), map(), term()) :: :ok
  def react(state, %{_: :inputPeerUser, user_id: id}, event) do
    case Agent.get(state, &Map.get(&1.bots, id)) do
      nil -> :ok
      bot -> spawn_replies(%{state: state}, id, bot, event)
    end
  end

  def react(_state, _peer, _event), do: :ok

  defp spawn_replies(fake, id, bot, event) do
    _pid =
      spawn(fn ->
        Process.sleep(20)
        for {text, opts} <- bot.(event), do: incoming(fake, id, text, opts)
      end)

    :ok
  end

  @doc "The id of the account logged in on this fake, for `FakeTelegram.Media`."
  @spec self_id(pid()) :: integer() | nil
  def self_id(state) do
    phone = Agent.get(state, & &1.signed_in)
    Agent.get(state, &get_in(&1, [:accounts, phone, :id]))
  end

  defp respond(state, message) do
    case Api.decode(message.body) do
      {:ok, %{_: :"help.getAppConfig"}} ->
        []

      {:ok, request} ->
        reply(message, answer(state, unwrap(request)))

      {:error, _error} ->
        []
    end
  end

  defp reply(_message, :no_answer), do: []

  defp reply(_message, {:transport, code}),
    do: [{:raw, <<4::little-32, code::little-32>>}, :close]

  defp reply(message, body), do: [{:send, FakeDC.rpc_result(message.msg_id, body)}]

  defp unwrap(%{_: :invokeWithLayer, query: query}), do: unwrap(query)
  defp unwrap(%{_: :initConnection, query: query}), do: unwrap(query)
  defp unwrap(%{_: :invokeWithoutUpdates, query: query}), do: unwrap(query)
  defp unwrap(request), do: request

  defp answer(state, %{_: method} = request) do
    :ok = record_call(state, request)
    :ok = record_sent(state, request)
    :ok = record_action(state, request)

    error = Agent.get_and_update(state, &pop_error(&1, method))
    scripted(error, state, request)
  end

  defp scripted({:transport, code}, _state, _request), do: {:transport, code}
  defp scripted({:answer, object}, _state, _request), do: encode(object)
  defp scripted(:no_answer, _state, _request), do: :no_answer
  defp scripted({:hold, owner, ref}, state, request), do: held(state, request, owner, ref)
  defp scripted({code, message}, _state, _request), do: rpc_error(code, message)
  defp scripted(nil, state, request), do: encode(handle(state, request))

  defp held(state, request, owner, ref) do
    send(owner, {:held, ref, self()})

    receive do
      {:release, ^ref} -> encode(handle(state, request))
      {:release, ^ref, :no_answer} -> :no_answer
    after
      5_000 -> :no_answer
    end
  end

  defp record_call(state, %{_: method} = request) do
    Agent.update(
      state,
      &%{&1 | calls: [method | &1.calls], requests: [{method, request} | &1.requests]}
    )
  end

  defp record_sent(state, %{_: name} = request)
       when name in [:"messages.sendMessage", :"messages.sendMedia", :"messages.sendMultiMedia"],
       do: Agent.update(state, &%{&1 | sent: [request | &1.sent]})

  defp record_sent(_state, _request), do: :ok

  defp record_action(state, %{_: name} = request)
       when name in @action_methods or name in @member_methods,
       do: Agent.update(state, &%{&1 | actions: [request | &1.actions]})

  defp record_action(_state, _request), do: :ok

  defp pop_error(fake, method) do
    case Map.get(fake.errors, method, []) do
      [error | rest] -> {error, put_in(fake, [:errors, method], rest)}
      [] -> {nil, fake}
    end
  end

  defp handle(state, %{_: method} = request) when method in @media_methods,
    do: FakeTelegram.Media.handle(state, request)

  defp handle(state, %{_: method} = request) when method in @file_methods,
    do: FakeTelegram.Files.handle(state, request)

  defp handle(state, %{_: method} = request) when method in @history_methods,
    do: FakeTelegram.History.handle(state, request)

  defp handle(state, %{_: method} = request) when method in @action_methods,
    do: FakeTelegram.Actions.handle(state, request)

  defp handle(state, %{_: method} = request) when method in @member_methods,
    do: FakeTelegram.Members.handle(state, request)

  defp handle(state, %{_: :"messages.deleteMessages", id: ids} = request) do
    count = length(ids)

    pts =
      Agent.get_and_update(state, fn fake ->
        next = fake.updates_state.pts + count
        {next, %{put_in(fake.updates_state.pts, next) | deleted: [request | fake.deleted]}}
      end)

    %{_: :"messages.affectedMessages", pts: pts, pts_count: count}
  end

  defp handle(state, %{_: :"channels.deleteMessages", channel: channel, id: ids} = request) do
    count = length(ids)

    pts =
      Agent.get_and_update(state, fn fake ->
        next = Map.get(fake.channel_pts, channel.channel_id, 0) + count
        channel_pts = Map.put(fake.channel_pts, channel.channel_id, next)
        {next, %{fake | channel_pts: channel_pts, deleted: [request | fake.deleted]}}
      end)

    %{_: :"messages.affectedMessages", pts: pts, pts_count: count}
  end

  defp handle(state, %{_: :"help.getConfig"}) do
    fake = Agent.get(state, & &1)
    others = for {id, port} <- fake.other_dcs, do: dc_option(id, port)
    cdns = for {id, port} <- fake.cdn_dcs, do: %{dc_option(id, port) | cdn: true}
    options = [dc_option(fake.dc, 443) | others] ++ cdns
    fields = [this_dc: fake.dc, test_mode: true, dc_options: options]
    Defaults.object(:config, Keyword.merge(fields, fake.config))
  end

  defp handle(state, %{_: :"auth.sendCode", phone_number: phone}) do
    case Agent.get(state, &{Map.fetch(&1.migrate, phone), Map.fetch(&1.sent_code, phone)}) do
      {{:ok, dc}, _sent} -> {:error, 303, "PHONE_MIGRATE_#{dc}"}
      {:error, {:ok, sent}} -> sent
      {:error, :error} -> sent_code(phone)
    end
  end

  defp handle(state, %{_: :"auth.signIn", phone_code: @code} = request) do
    phone = request.phone_number

    case Agent.get(state, &Map.get(&1.accounts, phone)) do
      nil -> Defaults.object(:"auth.authorizationSignUpRequired")
      %{password: nil} = account -> authorize(state, phone, account)
      %{password: _set} -> needs_password(state, phone)
    end
  end

  defp handle(_state, %{_: :"auth.signIn"}), do: {:error, 400, "PHONE_CODE_INVALID"}

  # A bot signs in under {:bot, token} where a user's phone would be: it has no phone.
  defp handle(state, %{_: :"auth.importBotAuthorization", bot_auth_token: token}) do
    case Agent.get(state, &{Map.fetch(&1.migrate, token), Map.fetch(&1.bot_tokens, token)}) do
      {{:ok, dc}, _bot} -> {:error, 303, "USER_MIGRATE_#{dc}"}
      {:error, :error} -> {:error, 400, "ACCESS_TOKEN_INVALID"}
      {:error, {:ok, bot}} -> sign_in_bot(state, token, bot)
    end
  end

  defp handle(state, %{_: :"auth.signUp", phone_number: phone} = request) do
    account = %{
      id: 1000 + :erlang.phash2(phone, 1000),
      password: nil,
      first_name: request.first_name
    }

    Agent.update(state, &put_in(&1, [:accounts, phone], account))
    authorize(state, phone, account)
  end

  defp handle(state, %{_: :"account.getPassword"}) do
    phone = Agent.get(state, & &1.signed_in)
    SRPServer.password_state(state, phone && password(state, phone))
  end

  defp handle(state, %{_: :"auth.checkPassword", password: check}) do
    phone = Agent.get(state, & &1.signed_in)

    if SRPServer.valid?(state, check),
      do: authorize(state, phone, Agent.get(state, &get_in(&1, [:accounts, phone]))),
      else: {:error, 400, "PASSWORD_HASH_INVALID"}
  end

  defp handle(state, %{_: :"account.updatePasswordSettings"} = request) do
    phone = Agent.get(state, & &1.signed_in)

    if password(state, phone) == nil or SRPServer.valid?(state, request.password),
      do: SRPServer.store(state, phone, request.new_settings),
      else: {:error, 400, "PASSWORD_HASH_INVALID"}
  end

  defp handle(state, %{_: :"users.getUsers", id: [%{_: :inputUser} = input]}) do
    case find(state, :user, input.user_id) do
      %{access_hash: hash} = user when hash == input.access_hash -> [user]
      _unknown -> {:error, 400, "USER_ID_INVALID"}
    end
  end

  defp handle(state, %{_: :"users.getUsers"}) do
    case Agent.get(state, & &1.signed_in) do
      nil -> {:error, 401, "AUTH_KEY_UNREGISTERED"}
      phone -> [user(phone, Agent.get(state, &get_in(&1, [:accounts, phone])))]
    end
  end

  defp handle(state, %{_: :"contacts.resolveUsername", username: name}) do
    wanted = String.downcase(name)
    peers = directory(state)

    case Enum.find(peers, &(downcase(&1[:username]) == wanted)) do
      nil -> {:error, 400, "USERNAME_NOT_OCCUPIED"}
      peer -> resolved(peer)
    end
  end

  defp handle(state, %{_: :"contacts.resolvePhone", phone: phone}) do
    peers = directory(state)

    case Enum.find(peers, &(&1._ == :user and &1.phone == phone)) do
      nil -> {:error, 400, "PHONE_NOT_OCCUPIED"}
      user -> resolved(user)
    end
  end

  defp handle(state, %{_: :"messages.getChats", id: ids}),
    do: %{_: :"messages.chats", chats: Enum.flat_map(ids, &List.wrap(find(state, :chat, &1)))}

  defp handle(state, %{_: :"channels.getChannels", id: [input]}) do
    case find(state, :channel, input.channel_id) do
      %{access_hash: hash} = channel when hash == input.access_hash ->
        %{_: :"messages.chats", chats: [channel]}

      _unknown ->
        {:error, 400, "CHANNEL_INVALID"}
    end
  end

  # As Telegram: a key that isn't logged in (any more) is refused.
  defp handle(state, %{_: :"auth.logOut"}) do
    case Agent.get_and_update(state, &{&1.signed_in, %{&1 | signed_in: nil}}) do
      nil -> {:error, 401, "AUTH_KEY_UNREGISTERED"}
      _phone -> Defaults.object(:"auth.loggedOut")
    end
  end

  defp handle(state, %{_: :"auth.exportLoginToken"}) do
    fake = Agent.get(state, & &1)

    case {fake.accepted_token, fake.qr_migrate} do
      {nil, _migrate} ->
        expires = System.os_time(:second) + fake.token_expires
        %{_: :"auth.loginToken", expires: expires, token: :crypto.strong_rand_bytes(16)}

      {_phone, dc} when is_integer(dc) ->
        %{_: :"auth.loginTokenMigrateTo", dc_id: dc, token: "migrated-token"}

      {phone, nil} ->
        token_accepted(state, phone)
    end
  end

  defp handle(state, %{_: :"auth.importLoginToken"}) do
    case Agent.get(state, & &1.accepted_token) do
      nil -> {:error, 400, "AUTH_TOKEN_INVALID"}
      phone -> token_accepted(state, phone)
    end
  end

  defp handle(state, %{_: :"messages.sendMessage"} = request) do
    answer = send_to(state, request.peer, request)
    react(state, request.peer, {:message, request.message})
    answer
  end

  defp handle(state, %{_: :"updates.getState"}) do
    server = Agent.get(state, & &1.updates_state)
    Map.merge(%{_: :"updates.state", unread_count: 0}, server)
  end

  defp handle(state, %{_: :"updates.getDifference"}) do
    Agent.get_and_update(state, fn
      %{differences: [next | rest]} = fake ->
        {next, %{fake | differences: rest}}

      fake ->
        empty = %{
          _: :"updates.differenceEmpty",
          date: fake.updates_state.date,
          seq: fake.updates_state.seq
        }

        {empty, fake}
    end)
  end

  defp handle(state, %{_: :"updates.getChannelDifference", pts: pts}) do
    Agent.get_and_update(state, fn
      %{channel_differences: [next | rest]} = fake ->
        {next, %{fake | channel_differences: rest}}

      fake ->
        {%{_: :"updates.channelDifferenceEmpty", final: true, pts: pts}, fake}
    end)
  end

  defp handle(_state, %{_: :"help.getNearestDc"}),
    do: %{_: :nearestDc, country: "MD", this_dc: 2, nearest_dc: 2}

  # A channel post comes back whole, with the random id it was sent with.
  defp send_to(state, %{_: :inputPeerChannel, channel_id: id} = input, request) do
    case find(state, :channel, id) do
      %{access_hash: hash} = channel when hash == input.access_hash ->
        channel_post(state, channel, request)

      _unknown ->
        {:error, 400, "CHANNEL_INVALID"}
    end
  end

  defp send_to(state, %{_: :inputPeerUser, user_id: id} = input, _request) do
    case find(state, :user, id) do
      %{access_hash: hash} when hash == input.access_hash -> short_sent(state)
      _unknown -> {:error, 400, "PEER_ID_INVALID"}
    end
  end

  # Saved Messages: like Telegram, the whole message, from and to ourselves, with out: false.
  defp send_to(state, %{_: :inputPeerSelf}, request) do
    self_id = self_id(state)
    %{id: id} = short = short_sent(state)
    self_peer = %{_: :peerUser, user_id: self_id}

    message =
      Defaults.object(:message,
        id: id,
        peer_id: self_peer,
        from_id: self_peer,
        message: request.message,
        date: 1_700_000_000,
        out: false
      )

    Defaults.object(:updates,
      updates: [
        %{_: :updateMessageID, id: id, random_id: request.random_id},
        %{_: :updateNewMessage, message: message, pts: short.pts, pts_count: 1}
      ]
    )
  end

  defp send_to(state, _chat, _request), do: short_sent(state)

  # Our own message: the answer carries the next pts, like the real server's.
  defp short_sent(state) do
    pts =
      Agent.get_and_update(state, fn fake ->
        next = fake.updates_state.pts + 1
        {next, put_in(fake.updates_state.pts, next)}
      end)

    %{_: :updateShortSentMessage, out: true, id: pts, pts: pts, pts_count: 1, date: 0}
  end

  defp channel_post(state, channel, request) do
    pts =
      Agent.get_and_update(state, fn fake ->
        next = Map.get(fake.channel_pts, channel.id, 0) + 1
        {next, put_in(fake.channel_pts[channel.id], next)}
      end)

    message =
      Defaults.object(:message,
        id: pts,
        peer_id: %{_: :peerChannel, channel_id: channel.id},
        message: request.message,
        date: 1_700_000_000,
        out: true,
        post: true
      )

    Defaults.object(:updates,
      updates: [
        %{_: :updateMessageID, id: pts, random_id: request.random_id},
        %{_: :updateNewChannelMessage, message: message, pts: pts, pts_count: 1}
      ],
      chats: [channel]
    )
  end

  defp directory(state), do: Agent.get(state, & &1.directory)

  defp find(state, kind, id) do
    kinds = %{
      user: [:user],
      chat: [:chat, :chatForbidden],
      channel: [:channel, :channelForbidden]
    }

    state
    |> directory()
    |> Enum.find(&(&1._ in kinds[kind] and &1.id == id))
  end

  defp resolved(%{_: :user, id: id} = user) do
    %{_: :"contacts.resolvedPeer", peer: %{_: :peerUser, user_id: id}, users: [user], chats: []}
  end

  defp resolved(%{_: :channel, id: id} = channel) do
    peer = %{_: :peerChannel, channel_id: id}
    %{_: :"contacts.resolvedPeer", peer: peer, users: [], chats: [channel]}
  end

  defp downcase(nil), do: nil
  defp downcase(name), do: String.downcase(name)

  defp sent_code(phone) do
    Defaults.object(:"auth.sentCode",
      type: Defaults.object(:"auth.sentCodeTypeApp", length: 5),
      phone_code_hash: "hash-#{:erlang.phash2(phone)}",
      timeout: 60
    )
  end

  # The scanned account logs in, or needs its 2FA password first.
  defp token_accepted(state, phone) do
    case Agent.get(state, &Map.fetch!(&1.accounts, phone)) do
      %{password: nil} = account ->
        %{_: :"auth.loginTokenSuccess", authorization: authorize(state, phone, account)}

      %{password: _set} ->
        needs_password(state, phone)
    end
  end

  defp authorize(state, phone, account) do
    Agent.update(state, &%{&1 | signed_in: phone})
    Defaults.object(:"auth.authorization", user: user(phone, account))
  end

  # SESSION_PASSWORD_NEEDED: the next account.getPassword and checkPassword are for this phone.
  defp needs_password(state, phone) do
    Agent.update(state, &%{&1 | signed_in: phone})
    {:error, 401, "SESSION_PASSWORD_NEEDED"}
  end

  defp sign_in_bot(state, token, bot) do
    account = Map.merge(bot, %{password: nil, bot: true})
    key = {:bot, token}
    Agent.update(state, &%{&1 | accounts: Map.put(&1.accounts, key, account)})
    authorize(state, key, account)
  end

  defp user({:bot, _token}, account) do
    Defaults.object(:user,
      id: account.id,
      first_name: Map.get(account, :first_name, "Test bot"),
      username: account.username,
      # bot and bot_info_version share a flag: a bot needs both.
      bot: true,
      bot_info_version: 1,
      self: true
    )
  end

  defp user(phone, account) do
    first_name = Map.get(account, :first_name, "Test")

    Defaults.object(:user,
      id: account.id,
      first_name: first_name,
      phone: phone,
      self: true
    )
  end

  defp dc_option(id, port),
    do: Defaults.object(:dcOption, id: id, ip_address: "127.0.0.1", port: port)

  defp encode({:error, code, message}), do: rpc_error(code, message)
  defp encode(true), do: <<0x997275B5::little-32>>

  defp encode(list) when is_list(list) do
    list
    |> Binary.encode_vector(&Api.encode/1)
    |> IO.iodata_to_binary()
  end

  defp encode(object) do
    object
    |> Api.encode()
    |> IO.iodata_to_binary()
  end

  defp rpc_error(code, message),
    do: FakeDC.encode(%{_: :rpc_error, error_code: code, error_message: message})
end

defmodule FakeTelegram.SRPServer do
  @moduledoc """
  The server side of 2FA SRP for `FakeTelegram`. It checks the client's proof from the
  server's side of the equations, `S = (A * v^u)^b mod p`, which makes it an independent check
  of `Telixir.MTProto.Crypto.SRP`.
  """

  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.Crypto.SRP
  alias Telixir.TL.Defaults

  @salt2 <<2::64>>

  @doc "Adds the verifier a client would have stored for an account created with a password."
  @spec with_verifier({String.t(), map()}) :: {String.t(), map()}
  def with_verifier({phone, %{password: password} = account}) when is_binary(password) do
    salt1 = :crypto.strong_rand_bytes(40)
    {:ok, verifier} = SRP.verifier(password, salt1, @salt2, 3, pad(DH.known_prime()))
    srp = %{salt1: salt1, salt2: @salt2, verifier: :binary.decode_unsigned(verifier)}
    {phone, Map.put(account, :srp, srp)}
  end

  def with_verifier(entry), do: entry

  @doc "`account.password` for an account without (`nil`) or with a password."
  @spec password_state(pid(), term()) :: map()
  def password_state(state, nil) do
    Defaults.object(:"account.password",
      has_password: false,
      new_algo: new_algo(state),
      new_secure_algo: Defaults.object(:securePasswordKdfAlgoUnknown),
      secure_random: <<0::256>>
    )
  end

  def password_state(state, _password) do
    phone = Agent.get(state, & &1.signed_in)
    srp = Agent.get(state, &get_in(&1, [:accounts, phone, :srp]))
    challenge = challenge(srp)
    Agent.update(state, &%{&1 | srp: challenge})

    Defaults.object(:"account.password",
      has_password: true,
      current_algo: %{algo(srp.salt1) | salt2: srp.salt2},
      srp_B: Agent.get(state, & &1.forced_srp_b) || pad(challenge.big_b),
      srp_id: challenge.id,
      hint: "the usual",
      new_algo: new_algo(state),
      new_secure_algo: Defaults.object(:securePasswordKdfAlgoUnknown),
      secure_random: <<0::256>>
    )
  end

  @doc "Whether an `inputCheckPasswordSRP` proves the password (each challenge works once)."
  @spec valid?(pid(), map()) :: boolean()
  def valid?(state, %{_: :inputCheckPasswordSRP, srp_id: id, A: a_bytes, M1: m1}) do
    case Agent.get_and_update(state, &{&1.srp, %{&1 | srp: nil}}) do
      %{id: ^id} = challenge -> expected_m1(challenge, :binary.decode_unsigned(a_bytes)) == m1
      _other -> false
    end
  end

  def valid?(_state, _check), do: false

  @doc "Applies `account.passwordInputSettings`: sets or removes the password."
  @spec store(pid(), String.t(), map()) :: true
  def store(state, phone, %{new_algo: %{_: :passwordKdfAlgoUnknown}}) do
    Agent.update(
      state,
      &update_in(&1, [:accounts, phone], fn account -> without_password(account) end)
    )

    true
  end

  def store(state, phone, %{new_algo: algo, new_password_hash: hash}) do
    srp = %{salt1: algo.salt1, salt2: algo.salt2, verifier: :binary.decode_unsigned(hash)}

    Agent.update(
      state,
      &update_in(&1, [:accounts, phone], fn account -> with_password(account, srp) end)
    )

    true
  end

  defp with_password(account, srp), do: Map.merge(account, %{password: :set, srp: srp})
  defp without_password(account), do: Map.delete(%{account | password: nil}, :srp)

  defp challenge(srp) do
    p = DH.known_prime()
    b = number(:crypto.strong_rand_bytes(256))
    k = number(:crypto.hash(:sha256, [pad(p), pad(3)]))
    big_b = rem(k * srp.verifier + DH.power(3, b, p), p)
    id = System.unique_integer([:positive])
    %{id: id, b: b, big_b: big_b, salt1: srp.salt1, salt2: srp.salt2, v: srp.verifier}
  end

  defp expected_m1(challenge, a) do
    p = DH.known_prime()
    u = number(:crypto.hash(:sha256, [pad(a), pad(challenge.big_b)]))
    base = rem(a * DH.power(challenge.v, u, p), p)
    shared_hash = :crypto.hash(:sha256, pad(DH.power(base, challenge.b, p)))
    p_hash = sha(pad(p))
    p_xor_g = :crypto.exor(p_hash, sha(pad(3)))
    salts = [sha(challenge.salt1), sha(challenge.salt2)]
    :crypto.hash(:sha256, [p_xor_g, salts, pad(a), pad(challenge.big_b), shared_hash])
  end

  defp new_algo(state), do: Agent.get(state, & &1.new_algo) || algo(<<1::64>>)

  defp algo(salt1) do
    %{
      _: :passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow,
      salt1: salt1,
      salt2: @salt2,
      g: 3,
      p: pad(DH.known_prime())
    }
  end

  defp sha(data), do: :crypto.hash(:sha256, data)
  defp number(bytes), do: :binary.decode_unsigned(bytes)
  defp pad(number), do: <<number::size(256)-unit(8)>>
end
