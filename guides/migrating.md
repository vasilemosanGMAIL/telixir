# Coming from Telethon, Pyrogram or mtcute

The ideas are the same: a client per account, peers by username or id, raw calls next to
friendly ones. What changes is the shape. Each account is a supervised process instead of an
object in an event loop, results are `{:ok, value} | {:error, %Telixir.Error{}}` instead of
exceptions, and handlers are modules matched by pattern instead of decorated functions.

Ids are Bot API style, as in all three (`-100...` for channels and supergroups), so ids you
stored with them still work once the client has seen the peer (see `Telixir.Peer`).

It runs **user and bot accounts**: bots log in with `Telixir.login(:bot, bot_token: token)`.

## Side by side

The other libraries' calls are their usual forms, shortened; their own docs have the exact
signatures.

| Task | Telethon | Pyrogram | mtcute | Telixir |
|---|---|---|---|---|
| Start | `TelegramClient(session, id, hash)` then `await client.start()` | `Client(name, id, hash)`, `async with app:` | `new TelegramClient({apiId, apiHash, storage})`, `await tg.start({...})` | `{Telixir, name: :me, api_id: id, api_hash: hash, storage: ...}` in your supervision tree |
| Log in | `client.start(phone=..., code_callback=...)` | prompts on first `app.start()` | `tg.start({phone, code: () => ..., password: () => ...})` | `Telixir.qr_login/2` or `Telixir.login(:me, phone: ..., code: fn _ -> ... end)` |
| Send | `await client.send_message("ana", "Hi")` | `await app.send_message("ana", "Hi")` | `await tg.sendText("ana", "Hi")` | `Telixir.send_message(:me, "@ana", "Hi")` |
| Reply | `await message.reply("Hi")` | `await message.reply("Hi")` | `await msg.replyText("Hi")` | `Telixir.reply(message, "Hi")` |
| Edit a stored message | `await client.edit_message("ana", 120, "Hi")` | `await app.edit_message_text("ana", 120, "Hi")` | `await tg.editMessage({chatId: "ana", message: 120, text: "Hi"})` | `{:ok, msg} = Telixir.message(:me, "@ana", 120)`, then `Telixir.edit_message(msg, "Hi")` |
| Formatting | `parse_mode="md"` | `parse_mode=ParseMode.MARKDOWN` | ``md`**Hi**` `` | `~m"**Hi**"` (checked at compile time) or `parse_mode: :markdown` |
| History | `client.iter_messages("ana", limit=50)` | `app.get_chat_history("ana", limit=50)` | `tg.iterHistory("ana", {limit: 50})` | `Telixir.stream_messages(:me, "@ana", limit: 50)` (a lazy `Stream`) |
| Dialogs | `client.iter_dialogs()` | `app.get_dialogs()` | `tg.iterDialogs()` | `Telixir.stream_dialogs(:me)` |
| Download | `await client.download_media(message, file=path)` | `await app.download_media(message, file_name=path)` | `await tg.downloadToFile(path, msg.media)` | `Telixir.download(message, to: path)` |
| Send a file | `await client.send_file("ana", path)` | `await app.send_document("ana", path)` | `tg.sendMedia(...)` | `Telixir.send_document(:me, "@ana", path)` |
| Forward | `await client.forward_messages("bob", messages)` | `await app.forward_messages("bob", from, ids)` | `tg.forwardMessagesById(...)` | `Telixir.forward_messages(:me, "@bob", messages)` |
| Handle messages | `@client.on(events.NewMessage(pattern="/start"))` | `@app.on_message(filters.command("start"))` | `dp.onNewMessage(filters.command("start"), ...)` | `def handle_message(%Telixir.Message{text: "/start" <> _} = msg, state)` in a `use Telixir.Handler` module |
| Buttons | `buttons=[Button.inline("Yes", b"yes")]` | `reply_markup=InlineKeyboardMarkup(...)` | `replyMarkup: BotKeyboard.inline(...)` | `buttons: [[Telixir.Button.callback("Yes", "yes")]]` |
| Button presses | `@client.on(events.CallbackQuery)`, `await event.answer("Ok")` | `@app.on_callback_query()`, `await query.answer("Ok")` | `dp.onCallbackQuery(...)`, `await query.answer({text})` | `def handle_callback(%Telixir.Callback{} = cb, state)`, `Telixir.answer(cb, "Ok")` |
| Members | `client.iter_participants(chat)` | `app.get_chat_members(chat)` | `tg.iterChatMembers(chat)` | `Telixir.stream_members(:me, chat)` (a lazy `Stream`; `filter: :admins`, `search: "ana"`) |
| Ban, kick | `client.edit_permissions(chat, user, view_messages=False)`, `client.kick_participant(chat, user)` | `app.ban_chat_member(chat, user)`, then `unban_chat_member` | `tg.call({_: "channels.editBanned", ...})` | `Telixir.ban(:me, chat, user)`, `Telixir.kick(:me, chat, user)` |
| Restrict, promote | `client.edit_permissions(chat, user, send_media=False)`, `client.edit_admin(chat, user, ...)` | `app.restrict_chat_member(...)`, `app.promote_chat_member(...)` | `tg.call({_: "channels.editBanned", ...})`, `tg.call({_: "channels.editAdmin", ...})` | `Telixir.restrict(:me, chat, user, [:send_media])`, `Telixir.promote(:me, chat, user, [:ban_users], rank: "Mod")` |
| Join, leave | `client(JoinChannelRequest(chat))`, `client(ImportChatInviteRequest(hash))` | `app.join_chat(link)`, `app.leave_chat(chat)` | `tg.call({_: "messages.importChatInvite", ...})` | `Telixir.join_chat(:me, link)`, `Telixir.leave_chat(:me, chat)` |
| Member joined / left | `@client.on(events.ChatAction)` | `@app.on_chat_member_updated()` | raw updates | `def handle_member(%Telixir.MemberUpdate{change: :joined} = update, state)` |
| Commands with arguments | `events.NewMessage(pattern=r"/offer(?:@\w+)? (.+)")` | `filters.command("offer")`, `message.command` | `filters.command("offer")` | `def handle_command("offer", args, msg, state)`: only this bot's commands (`/offer@other_bot` isn't one) |
| Scenes, multi-step dialogs | `client.conversation(...)` | (plugin) | `WizardScene` | the chat's state in `Telixir.Handler` (`{:state, :next_step}`); see the "Multi-step dialogs" guide |
| Per-user rate limit | (by hand) | (by hand) | see its dispatcher docs | `{MyBot, client: :bot, rate_limit: {3, 1_000}}`, `handle_limited/2` |
| Full profile | `client(GetFullUserRequest(user))`, `GetFullChannelRequest` | `app.get_chat(chat)` (`bio`, `members_count`, ...) | `tg.getFullChat(chat)` | `Telixir.get_chat_info(:me, chat)`: `about`, `members_count`, `invite_link`, `bot_commands`, ... |
| Edit profile | `client(UpdateProfileRequest(first_name=..., about=...))`, `UpdateUsernameRequest` | `app.update_profile(first_name=..., bio=...)`, `app.set_username(...)` | `tg.updateProfile({...})`, `tg.updateUsername(...)` | `Telixir.update_profile(:me, first_name: "Ana", about: "...")`, `Telixir.set_username(:me, "ana_rentals")` |
| Contacts | `client(GetContactsRequest(0))`, `ImportContactsRequest([...])` | `app.get_contacts()`, `app.import_contacts([...])` | `tg.getContacts()`, `tg.importContact(...)` | `Telixir.get_contacts(:me)`, `Telixir.add_contacts(:me, [%Telixir.Contact{phone: ..., first_name: ...}])` |
| Block | `client(BlockRequest(user))` | `app.block_user(user)` | `tg.blockUser(user)` | `Telixir.block(:me, user)`, `Telixir.unblock(:me, user)` |
| Search everywhere | `client(SearchGlobalRequest(...))`, `client(SearchRequest(q))` for chats | `app.search_global(q)` | `tg.iterSearchGlobal({query})` | `Telixir.search_messages(:me, q)` (a lazy `Stream`), `Telixir.search_chats(:me, q)` |
| Bot command menu | `client(SetBotCommandsRequest(scope, lang, commands))` | `app.set_bot_commands([BotCommand("start", "...")])` | `tg.setMyCommands({commands: [...]})` | `Telixir.set_commands(:bot, [{"start", "Start over"}], scope: :group_admins)` |
| Wait for a reply | `async with client.conversation("bot") as conv:` | (plugin) | `Conversation` | `Telixir.conversation(:me, "@bot", fn conv -> ... end)` |
| Raw call | `await client(functions.help.GetConfigRequest())` | `await app.invoke(functions.help.GetConfig())` | `await tg.call({_: "help.getConfig"})` | `Telixir.invoke(:me, %{_: :"help.getConfig"})` |
| Flood waits | `flood_sleep_threshold` | `sleep_threshold` | `floodSleepThreshold` | `flood_sleep_threshold:` (60 s by default) |

## What's different

- **Errors are values.** Match on `{:error, %Telixir.Error{type: :flood_wait, value: seconds}}`
  instead of catching `FloodWaitError`. The functions that return a value or `:ok` also
  have a `!` variant that raises, for scripts (streams raise while they're read).
- **No event loop to run.** The client starts with your application and reconnects by itself.
  Calls block the calling process only; many processes can call one account at once.
- **Handlers run per chat.** A chat's messages run in order, different chats in parallel,
  each chat with its own state, which `init_chat/2` sets up. A crash skips the update and the
  chat goes on.
- **Raw objects are maps.** `%{_: :inputPeerSelf}` instead of generated classes, checked
  against the schema before sending (`Telixir.TL.Check`). `Telixir.input_peer/3` gives the `InputPeer` for
  any peer form.
- **Sessions are encrypted.** A Telethon `StringSession` or a Pyrogram session string can be
  brought over, with no new login: `Telixir.Session.from_string/2`, then `Telixir.Session.seal/2` for
  `Telixir.Storage.String` (see `Telixir.Session`). Telethon's needs the account's user id, which its
  string doesn't hold. A Telethon `.session` file (SQLite) isn't read: turn it into a
  `StringSession` in Telethon first (`StringSession.save(client.session)`), or log in once
  with `Telixir.qr_login/2`. Stop the old library before starting this one on the same session.
- **Testing.** `Telixir.Test.Fake` runs your handlers against a fake Telegram in CI, with no
  network or account; `Telixir.Test` runs live end-to-end tests of your bots from ExUnit.
