# Live login check against Telegram's PRODUCTION servers, with an account you own.
#
# Telegram's test servers stopped accepting the documented code for random 99966 test
# numbers in 2026 (see test/tg/e2e_test.exs), so this checks the step-3 login flow for real:
#
#   1. log in step by step: send the code, sign in, and the 2FA password if the account has one
#   2. restart the client on the same encrypted session file: still logged in, same user
#   3. log out, which revokes the session on Telegram's side
#
# It never signs up a new account and never changes 2FA. Telegram will show a "new login"
# notice in your apps: that's this check.
#
# Run it yourself, from the repository root, in your own terminal:
#
#     $env:TG_API_ID = "..."; $env:TG_API_HASH = "..."     # PowerShell (or export in bash)
#     mix run apps/telixir/scripts/live_login.exs
#     mix run apps/telixir/scripts/live_login.exs --trace    # plus a timeline of requests
#     mix run apps/telixir/scripts/live_login.exs --qr       # log in by QR code instead
#     mix run apps/telixir/scripts/live_login.exs --qr --updates 60   # and watch updates
#     mix run apps/telixir/scripts/live_login.exs --qr --send   # and send to Saved Messages
#     mix run apps/telixir/scripts/live_login.exs --qr --conversation 60   # and wait for you
#     mix run apps/telixir/scripts/live_login.exs --qr --send --photo me.jpg  # and photos
#     mix run apps/telixir/scripts/live_login.exs --qr --bot @some_bot --command /start
#
# `--updates SECONDS` subscribes after the restart (Telixir.subscribe/1) and prints the type of
# each
# update that arrives, never its content: send yourself a message (Saved Messages) meanwhile.
# A Telixir.Handler runs alongside and prints each typed message and edit it gets: the
# kind of chat, whether it's yours, and the outgoing flag; never text or names.
#
# `--send` sends one message to your own Saved Messages ("me"), reads yourself back
# with Telixir.get_chat/2, and resolves the public @telegram channel by username. It messages no
# one else. Only ids and types are printed. It also sends a formatted message (a ~m sigil:
# bold, italic, code and a link) and checks that Telegram kept its entities.
#
# `--send` also covers editing the formatted message, a document and an album of two
# files. `--photo PATH` (one of your images: Telegram checks photos are real images) also
# sends it as a photo and an album of two photos. All of it goes to Saved Messages only.
#
# `--bot @name` sends `--command` (default /start) to a bot, waits for a reply with
# callback buttons (up to three replies), presses the first one, and waits for what the bot
# sends next. It prints button types and counts, never labels or texts.
#
# `--conversation SECONDS` opens a Telixir.conversation/4 in Saved Messages, sends a
# prompt there, and waits that long for you to write something in Saved Messages (from your
# phone, say). It prints the answer's entity types, never its text.
#
# `--trace` prints method names, result types, DC moves, reconnects and resends, never request
# or result contents.
#
# `--qr` logs in with Telixir.Auth.qr_login/2: scan the code in Telegram on your phone (Settings →
# Devices → Link Desktop Device); no phone number or login code is typed. The code is drawn
# in the terminal with EQRCode (a dev-only dependency); a new one appears every ~30 seconds.
#
# The phone number, the code and the password are typed at prompts. None of them, nor the API
# hash, is stored, logged or printed. The session file lives in a fresh temporary directory
# with a random key, and is deleted at the end, even when a check fails.

# A terminal script: printing progress is its job, and it drives the whole client, so it
# depends on more modules than library code may.
# credo:disable-for-this-file Credo.Check.Refactor.IoPuts
# credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies

# --trace uses :dbg from runtime_tools; load it before the modules below are compiled.
Mix.ensure_application!(:runtime_tools)

defmodule LiveLogin do
  @moduledoc false

  import Telixir.Text, only: :sigils

  alias Telixir.Auth
  alias Telixir.Auth.CodeSent

  @doc "Runs the checks; returns `:ok` or `{:error, reason}` (a message without secrets)."
  @spec run() :: :ok | {:error, String.t()}
  def run do
    with {:ok, credentials} <- credentials() do
      dir = Path.join(System.tmp_dir!(), "telixir_live_login_" <> random_hex(8))
      File.mkdir_p!(dir)

      storage =
        {Telixir.Storage.File,
         path: Path.join(dir, "live.session"), key: :crypto.strong_rand_bytes(32)}

      opts = [test: false, storage: storage]

      try do
        checks(opts, credentials)
      after
        revoke(opts, credentials)
        File.rm_rf!(dir)
      end
    end
  end

  defp checks(opts, credentials) do
    first = start(opts, credentials)
    login = if "--qr" in System.argv(), do: &log_in_qr/1, else: &log_in/1

    with {:ok, user_id} <- login.(first),
         :ok <- step("logged in"),
         :ok <- stop(first) do
      after_restart(start(opts, credentials), user_id)
    end
  end

  defp after_restart(client, user_id) do
    with :ok <- still_logged_in(client, user_id),
         :ok <- step("still logged in after a restart, same user"),
         :ok <- check_messages(client, user_id),
         :ok <- converse(client, user_id),
         :ok <- press_bot_button(client),
         :ok <- watch_updates(client),
         :ok <- log_out(client),
         :ok <- step("logged out"),
         :ok <- confirm_revoked(client) do
      step("Telegram rejects the session key now: it's revoked")
    end
  end

  defp check_messages(client, user_id) do
    if "--send" in System.argv(), do: send_and_resolve(client, user_id), else: :ok
  end

  defp send_and_resolve(client, user_id) do
    text = "Telixir: live check"

    with {:ok, %Telixir.Message{chat_id: ^user_id, outgoing?: true} = sent} <-
           Telixir.send_message(client, "me", text),
         :ok <- step("sent a message to Saved Messages (id #{sent.id})"),
         {:ok, %Telixir.User{id: ^user_id}} <- Telixir.get_chat(client, "me"),
         :ok <- step("read yourself back with get_chat"),
         {:ok, %Telixir.Chat{type: type, id: id}} <- Telixir.get_chat(client, "@telegram"),
         :ok <- step("resolved @telegram by username: a #{type}, id #{id}") do
      formatting_and_media(client, user_id)
    else
      {:error, %Telixir.Error{} = error} -> {:error, explain("messages", error)}
      unexpected -> {:error, "messages: unexpected " <> shape(unexpected, user_id)}
    end
  end

  # Steps 5c and 5d: formatting, editing, files and photos, all in Saved Messages.
  defp formatting_and_media(client, user_id) do
    with {:ok, formatted} <- send_formatted(client, user_id),
         :ok <- check_edit(formatted),
         :ok <- send_files(client) do
      send_photos(client)
    end
  end

  defp send_formatted(client, user_id) do
    label = "snake_case_value"
    url = "https://core.telegram.org/api/entities"

    text =
      ~m"**Telixir**: __formatted__ check, `#{label}`, [entities](#{url})"

    sent = types(text.entities)

    case Telixir.send_message(client, "me", text) do
      {:ok, %Telixir.Message{text: same, entities: entities} = message} when same == text.text ->
        kept = types(entities)

        if kept == sent do
          step("sent a formatted message; Telegram kept its entities: #{inspect(kept)}")
          {:ok, message}
        else
          {:error, "formatting: sent #{inspect(sent)}, Telegram kept #{inspect(kept)}"}
        end

      {:ok, %Telixir.Message{}} ->
        {:error, "formatting: Telegram changed the text"}

      {:error, error} ->
        {:error, explain("formatted message", error)}

      unexpected ->
        {:error, "formatting: unexpected " <> shape(unexpected, user_id)}
    end
  end

  defp check_edit(message) do
    text = ~m"**Telixir**: edited"

    case Telixir.edit_message(message, text) do
      {:ok, %Telixir.Message{id: id, text: same, edit_date: %DateTime{}}}
      when id == message.id and same == text.text ->
        step("edited it; Telegram returned the new text with an edit date")

      {:ok, %Telixir.Message{}} ->
        {:error, "edit: Telegram returned a different message or text"}

      {:error, error} ->
        {:error, explain("edit", error)}
    end
  end

  # A small text file and an album of two, to Saved Messages: no image is needed.
  defp send_files(client) do
    file = {:binary, "Telixir live check\n", "live_check.txt"}
    files = [{:document, file}, {:document, {:binary, "second file\n", "step5d-2.txt"}}]

    with {:ok, %Telixir.Message{media: %Telixir.Document{file_name: "live_check.txt"}}} <-
           Telixir.send_document(client, "me", file, caption: "a document"),
         :ok <- step("sent a document; it came back as a Telixir.Document with its file name"),
         {:ok, [%Telixir.Message{album_id: album} = first, %Telixir.Message{album_id: album}]}
         when album != nil <-
           Telixir.send_album(client, "me", files, caption: "an album") do
      step(
        "sent an album of 2 files: both share album id #{album}, caption on the first: " <>
          "#{first.text != ""}"
      )
    else
      {:error, error} -> {:error, explain("files", error)}
      _unexpected -> {:error, "files: Telegram's answer wasn't the expected messages"}
    end
  end

  # Only with --photo PATH: Telegram checks that a photo is a real image.
  defp send_photos(client) do
    {opts, _rest, _other} = OptionParser.parse(System.argv(), strict: [photo: :string])

    case opts[:photo] do
      nil -> :ok
      path -> send_photo_and_album(client, path)
    end
  end

  defp send_photo_and_album(client, path) do
    with {:ok, %Telixir.Message{media: %Telixir.Photo{width: width, height: height}}} <-
           Telixir.send_photo(client, "me", path, caption: "a photo"),
         :ok <- step("sent a photo; Telegram stored it at #{width}x#{height}"),
         {:ok, [_one, _two] = album} <- Telixir.send_album(client, "me", [path, path]),
         true <- Enum.all?(album, &match?(%Telixir.Photo{}, &1.media)) do
      step("sent an album of 2 photos")
    else
      {:error, error} -> {:error, explain("photos", error)}
      _unexpected -> {:error, "photos: Telegram's answer wasn't the expected messages"}
    end
  end

  # Only with --bot @name: a command, then the first callback button of its reply. Prints
  # types and counts only.
  defp press_bot_button(client) do
    {opts, _rest, _other} =
      OptionParser.parse(System.argv(), strict: [bot: :string, command: :string])

    case opts[:bot] do
      nil -> :ok
      bot -> talk_to_bot(client, bot, opts[:command] || "/start")
    end
  end

  defp talk_to_bot(client, bot, command) do
    result =
      Telixir.conversation(client, bot, fn conversation ->
        with {:ok, _sent} <- Telixir.Conversation.send_message(conversation, command),
             {:ok, with_buttons} <- reply_with_buttons(conversation, 3) do
          press_first_callback(conversation, with_buttons)
        end
      end)

    case result do
      {:ok, :ok} -> :ok
      {:ok, {:error, error}} -> {:error, explain("bot", error)}
      {:error, error} -> {:error, explain("bot", error)}
    end
  end

  defp reply_with_buttons(_conversation, 0),
    do: {:error, Telixir.Error.new(:no_buttons, "no reply of the bot had callback buttons")}

  defp reply_with_buttons(conversation, left) do
    with {:ok, reply} <- Telixir.Conversation.get_response(conversation) do
      buttons = List.flatten(reply.buttons)

      IO.puts(
        "    bot reply: #{length(buttons)} button(s) #{inspect(Enum.map(buttons, & &1.type))}"
      )

      if Enum.any?(buttons, &(&1.type == :callback)),
        do: {:ok, reply},
        else: reply_with_buttons(conversation, left - 1)
    end
  end

  defp press_first_callback(conversation, reply) do
    buttons = List.flatten(reply.buttons)
    button = Enum.find(buttons, &(&1.type == :callback))

    with {:ok, %Telixir.CallbackAnswer{} = answer} <- Telixir.click(reply, button) do
      step("pressed a callback button; the bot answered (notification: #{answer.text != nil})")

      case Telixir.Conversation.get_response(conversation, timeout: 15_000) do
        {:ok, next} ->
          step("the bot then sent a message (#{length(List.flatten(next.buttons))} buttons)")

        {:error, _none} ->
          step("the bot sent no message after the press within 15 s")
      end
    end
  end

  defp converse(client, user_id) do
    {opts, _rest, _other} = OptionParser.parse(System.argv(), strict: [conversation: :integer])

    case opts[:conversation] do
      nil -> :ok
      seconds -> wait_for_answer(client, seconds, user_id)
    end
  end

  # Only the answer's entity types are printed: its text is yours. Every update that arrives
  # meanwhile is listed too (type, which chat, out flag), so a timeout shows what came instead.
  defp wait_for_answer(client, seconds, user_id) do
    prompt = ~m"Telixir: reply here within **#{seconds} s**, any text"

    IO.puts(
      "  conversation: from now on, write something in Saved Messages (the chat with " <>
        "yourself) within #{seconds} s"
    )

    :ok = Telixir.subscribe(client)
    result = Telixir.conversation(client, "me", &answer(&1, prompt, seconds * 1_000))
    :ok = Telixir.unsubscribe(client)
    print_arrivals(user_id)

    case result do
      {:ok, {:ok, %Telixir.Message{entities: entities}}} ->
        step("conversation: got your answer, entities #{inspect(types(entities))}")

      {:ok, {:error, error}} ->
        {:error, explain("conversation", error)}

      {:error, error} ->
        {:error, explain("conversation", error)}
    end
  end

  defp answer(conversation, prompt, timeout) do
    with {:ok, _prompt} <- Telixir.Conversation.send_message(conversation, prompt),
         {:ok, answer} <- Telixir.Conversation.get_response(conversation, timeout: timeout),
         :ok <- Telixir.Conversation.mark_read(conversation) do
      {:ok, answer}
    end
  end

  defp types(entities) do
    types = Enum.map(entities, & &1.type)
    Enum.sort(types)
  end

  # What an answer looks like, without its content: types, flags, and whose id it is.
  defp shape({:ok, %Telixir.Message{} = message}, user_id) do
    chat = id_kind(message.chat_id, user_id)
    sender = id_kind(message.sender_id, user_id)
    raw = message.raw || %{}

    "Telixir.Message: chat #{chat}, sender #{sender}, outgoing? #{message.outgoing?}, " <>
      "raw #{raw[:_]} (out: #{inspect(raw[:out])}, peer_id: #{peer_kind(raw[:peer_id])})"
  end

  defp shape({:ok, %Telixir.User{id: id}}, user_id), do: "Telixir.User, #{id_kind(id, user_id)}"
  defp shape({:ok, %Telixir.Chat{type: type}}, _user_id), do: "Telixir.Chat of type #{type}"
  defp shape({:ok, %{__struct__: module}}, _user_id), do: "{:ok, %#{inspect(module)}{}}"
  defp shape({:ok, %{_: name}}, _user_id), do: "{:ok, #{name}}"
  defp shape(other, _user_id) when is_tuple(other), do: "a #{tuple_size(other)}-tuple"
  defp shape(_other, _user_id), do: "a value that isn't a tuple"

  defp id_kind(nil, _user_id), do: "nil"
  defp id_kind(id, id), do: "= your id"

  defp id_kind(id, _user_id) do
    {kind, _raw_id} = Telixir.Peer.split_id(id)
    "a #{kind} (not you)"
  end

  defp peer_kind(%{_: name}), do: to_string(name)
  defp peer_kind(other), do: inspect(other)

  # The updates that reached the client during the conversation, grouped; no content.
  defp print_arrivals(user_id) do
    arrivals = drain_updates(user_id, [])
    IO.puts("  updates during the conversation: #{length(arrivals)}")

    arrivals
    |> Enum.frequencies()
    |> Enum.each(fn {what, count} -> IO.puts("    #{what} x#{count}") end)
  end

  defp drain_updates(user_id, acc) do
    receive do
      {:telixir_update, _name, update, _entities} ->
        drain_updates(user_id, [arrival(update, user_id) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp arrival(%{_: type, message: %{peer_id: %{} = peer} = message}, user_id) do
    out = inspect(Map.get(message, :out))
    chat = where(Telixir.Peer.from_tl(peer), user_id)
    "#{type} in #{chat}, #{message[:_]}, out: #{out}"
  end

  defp arrival(%{_: type, peer: %{_: _kind} = peer}, user_id) do
    chat = where(Telixir.Peer.from_tl(peer), user_id)
    "#{type} in #{chat}"
  end

  defp arrival(%{_: type}, _user_id), do: to_string(type)

  defp where(user_id, user_id), do: "Saved Messages"

  defp where(chat_id, _user_id) do
    {kind, _raw_id} = Telixir.Peer.split_id(chat_id)
    "another #{kind} chat"
  end

  defp watch_updates(client) do
    case updates_seconds() do
      nil ->
        :ok

      seconds ->
        :ok = Telixir.subscribe(client)
        {:ok, _handler} = LiveLogin.Printer.start_link(client: client, outgoing: true)
        IO.puts("  watching updates for #{seconds} s: send yourself a message (Saved Messages)")
        deadline = System.monotonic_time(:millisecond) + seconds * 1_000
        step("received #{print_updates(deadline, 0)} update(s)")
    end
  end

  # Types only: an update's content can be private.
  defp print_updates(deadline, count) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:telixir_update, _name, %{_: type}, _entities} ->
        IO.puts("    update: #{type}")
        print_updates(deadline, count + 1)
    after
      wait -> count
    end
  end

  defp updates_seconds do
    {opts, _rest, _other} = OptionParser.parse(System.argv(), strict: [updates: :integer])
    opts[:updates]
  end

  # Whatever happened above, never leave a live session behind: reopen the session file and
  # log out if it's still logged in.
  defp revoke(opts, credentials) do
    stop_all()
    client = start(opts, credentials)

    if Telixir.authorized?(client) do
      IO.puts("  cleanup - logging out the session a failed check left behind")
      Telixir.log_out(client)
    end

    stop_all()
  end

  defp log_in(client) do
    phone = prompt("Phone number, international format (+...): ")

    with {:ok, %CodeSent{} = sent} <- Auth.send_code(client, phone),
         code = prompt("Code (#{sent.length || "?"} digits, sent by #{sent.type}): "),
         {:ok, user} <- sign_in(client, sent, code) do
      {:ok, user.id}
    else
      {:error, %Telixir.Error{} = error} -> {:error, explain("login", error)}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  end

  defp log_in_qr(client) do
    IO.puts("Scan this in Telegram on your phone: Settings → Devices → Link Desktop Device")

    result =
      Auth.qr_login(client,
        qr: &LiveLogin.Qr.show/1,
        password: fn hint -> password("2FA password (hint: #{hint}): ") end,
        timeout: 180_000
      )

    case result do
      {:ok, user} -> {:ok, user.id}
      {:password_required, _hint} -> {:error, "QR login: the 2FA password wasn't asked for"}
      {:error, error} -> {:error, explain("QR login", error)}
    end
  end

  defp sign_in(client, sent, code) do
    case Auth.sign_in(client, sent, code) do
      {:ok, user} ->
        {:ok, user}

      {:password_required, %{hint: hint}} ->
        Auth.check_password(client, password("2FA password (hint: #{hint}): "))

      {:sign_up_required, _sent} ->
        {:error, "this number has no Telegram account; the check never signs one up"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp still_logged_in(client, user_id) do
    case {Telixir.authorized?(client), Telixir.me(client)} do
      {true, {:ok, %Telixir.User{id: ^user_id}}} -> :ok
      {false, _me} -> {:error, "the restarted client wasn't logged in"}
      {true, {:ok, %Telixir.User{}}} -> {:error, "the restarted client is a different user"}
      {true, {:error, error}} -> {:error, explain("me after restart", error)}
    end
  end

  # The proof from Telegram's side: a request with the logged-out key must be refused (401).
  defp confirm_revoked(client) do
    case Telixir.me(client) do
      {:error, %Telixir.Error{code: 401}} -> :ok
      {:ok, _user} -> {:error, "Telegram still accepts the session after log_out"}
      {:error, error} -> {:error, explain("checking the logout", error)}
    end
  end

  defp log_out(client) do
    case Telixir.log_out(client) do
      :ok ->
        if Telixir.authorized?(client), do: {:error, "still logged in after log_out"}, else: :ok

      {:error, error} ->
        {:error, explain("log_out", error)}
    end
  end

  # The API credentials stay in a closure: it prints as #Function<...>, never its values.
  defp credentials do
    case {System.get_env("TG_API_ID"), System.get_env("TG_API_HASH")} do
      {id, hash} when is_binary(id) and is_binary(hash) ->
        case Integer.parse(id) do
          {api_id, ""} -> {:ok, fn -> [api_id: api_id, api_hash: hash] end}
          _other -> {:error, "TG_API_ID must be your app's numeric api_id"}
        end

      _missing ->
        {:error, "set TG_API_ID and TG_API_HASH (from my.telegram.org) first"}
    end
  end

  defp start(opts, credentials) do
    name = {:live_login, make_ref()}

    # Telixir.child_spec/1 keeps the checked config, whose inspect/1 hides the API hash and
    # storage.
    spec = Telixir.child_spec([name: name] ++ opts ++ credentials.())
    {:ok, _pid} = Supervisor.start_child(LiveLogin.Supervisor, spec)
    name
  end

  defp stop(name) do
    case Supervisor.terminate_child(LiveLogin.Supervisor, {Telixir, name}) do
      :ok -> Supervisor.delete_child(LiveLogin.Supervisor, {Telixir, name})
      {:error, :not_found} -> :ok
    end
  end

  defp stop_all do
    for {id, _pid, _type, _modules} <- Supervisor.which_children(LiveLogin.Supervisor) do
      :ok = Supervisor.terminate_child(LiveLogin.Supervisor, id)
      Supervisor.delete_child(LiveLogin.Supervisor, id)
    end

    :ok
  end

  defp prompt(text) do
    case IO.gets(text) do
      line when is_binary(line) -> String.trim(line)
      _eof -> ""
    end
  end

  # Hidden input where the terminal supports it; otherwise it falls back to a visible prompt.
  defp password(text) do
    IO.write(text)

    case :io.get_password() do
      chars when is_list(chars) or is_binary(chars) ->
        IO.write("\n")
        typed = IO.chardata_to_string(chars)
        String.trim(typed)

      _unsupported ->
        prompt("(input will be visible) ")
    end
  end

  defp explain(step, %Telixir.Error{type: type, code: code, message: message}),
    do: "#{step} failed: #{type} (#{code || "no code"}: #{message})"

  defp step(text) do
    IO.puts("  ok - " <> text)
    :ok
  end

  defp random_hex(bytes) do
    bytes
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end
end

defmodule LiveLogin.Printer do
  @moduledoc """
  The `Telixir.Handler` of `--updates`: prints what each typed message, edit or deletion is, never
  its content.
  """

  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{} = message, _state), do: print("message", message)

  @impl Telixir.Handler
  def handle_edit(%Telixir.Message{} = message, _state), do: print("edit", message)

  @impl Telixir.Handler
  def handle_delete(%Telixir.Deleted{chat_id: chat_id, message_ids: ids}, _state) do
    where =
      case chat_id do
        nil -> "a chat it hadn't seen messages of"
        id -> "a #{elem(Telixir.Peer.split_id(id), 0)} chat"
      end

    IO.puts("    handler: #{length(ids)} message(s) deleted in #{where}")
    :ok
  end

  defp print(what, %Telixir.Message{chat_id: chat_id, outgoing?: outgoing?, sender_id: sender}) do
    {kind, _raw_id} = Telixir.Peer.split_id(chat_id)

    from =
      cond do
        sender == nil -> "nobody named (a channel post)"
        outgoing? -> "you"
        sender == chat_id -> "the chat itself"
        true -> "someone"
      end

    IO.puts("    handler: #{what} in a #{kind} chat, from #{from}, outgoing? #{outgoing?}")
    :ok
  end
end

defmodule LiveLogin.Qr do
  @moduledoc """
  Draws a QR code in the terminal: two module rows per line with `▀`, in explicit black and
  white (so dark terminal themes don't invert it), inside the 4-module quiet zone scanners
  need.
  """

  @quiet 4

  @doc "Draws `qr`'s URL as a QR code, with when it expires."
  @spec show(Telixir.Auth.QrCode.t()) :: :ok
  def show(%Telixir.Auth.QrCode{url: url, expires_at: expires_at}) do
    %{matrix: matrix} = EQRCode.encode(url)
    {rows, blank} = frame(matrix)
    IO.puts("")

    rows
    |> Enum.chunk_every(2, 2, [blank])
    |> Enum.each(&draw_pair/1)

    time = Calendar.strftime(expires_at, "%H:%M:%S")
    IO.puts("  (expires #{time} UTC; a new code follows until you scan one)")
  end

  # The module rows inside the quiet zone, and a blank row (to even out the last pair).
  defp frame(matrix) do
    rows = for row <- Tuple.to_list(matrix), do: pad(Tuple.to_list(row))
    [first | _rest] = rows
    blank = List.duplicate(0, length(first))
    margin = List.duplicate(blank, @quiet)
    {margin ++ rows ++ margin, blank}
  end

  defp draw_pair([top, bottom]) do
    text = line(top, bottom)
    IO.puts(text)
  end

  defp pad(row), do: List.duplicate(0, @quiet) ++ row ++ List.duplicate(0, @quiet)

  # Foreground = top module, background = bottom module; reset at the end of the line.
  defp line(top, bottom), do: IO.iodata_to_binary([Enum.zip_with(top, bottom, &cell/2), "\e[0m"])

  defp cell(top, bottom),
    do: ["\e[", color(top, "30", "97"), ";", color(bottom, "40", "107"), "m▀"]

  defp color(1, dark, _light), do: dark
  defp color(_module, _dark, light), do: light
end

defmodule LiveLogin.Trace do
  @moduledoc """
  `--trace`: a timeline of what goes over the wire, with Erlang call tracing. It prints method
  names, result types, DC ids, reconnects and resends, and what reaches the updates engine
  (update constructor names, seq numbers, timers), never request, result or update contents,
  so no phone number, code, hash, key or message text.
  """

  @doc "Starts tracing the request path."
  @spec start() :: :ok
  def start do
    start = System.monotonic_time(:millisecond)
    {:ok, _tracer} = :dbg.tracer(:process, {&handle(&1, &2, start), nil})
    {:ok, _flags} = :dbg.p(:all, :c)
    return = [{:_, [], [{:return_trace}]}]
    {:ok, _invoke} = :dbg.tpl(Telixir.MTProto.Session, :invoke, 3, return)
    {:ok, _send} = :dbg.tpl(Telixir.MTProto.Session.Outbox, :request, 2, [])
    {:ok, _reconnect} = :dbg.tpl(Telixir.MTProto.Session.Outbox, :reconnect, 2, [])
    {:ok, _connect} = :dbg.tpl(Telixir.Client.Connection, :connect, 1, [])
    {:ok, _move} = :dbg.tpl(Telixir.Client.Connection, :move, 2, [])
    {:ok, _cast} = :dbg.tpl(Telixir.Client.Updates, :handle_cast, 2, [])
    {:ok, _info} = :dbg.tpl(Telixir.Client.Updates, :handle_info, 2, [])
    :ok
  end

  defp handle(
         {:trace, _pid, :call, {Telixir.Client.Updates, :handle_cast, [message, _s]}},
         acc,
         t0
       ),
       do: line(t0, "engine <- #{engine_message(message)}", acc)

  defp handle({:trace, _pid, :call, {Telixir.Client.Updates, :handle_info, [timer, _s]}}, acc, t0)
       when timer in [:gap, :idle, :retry],
       do: line(t0, "engine timer: #{timer}", acc)

  defp handle(
         {:trace, _pid, :call, {Telixir.MTProto.Session, :invoke, [_session, request, _t]}},
         acc,
         t0
       ),
       do: line(t0, "invoke #{method(request)}", acc)

  defp handle(
         {:trace, _pid, :return_from, {Telixir.MTProto.Session, :invoke, 3}, result},
         acc,
         t0
       ),
       do: line(t0, "  -> #{result(result)}", acc)

  defp handle({:trace, _pid, :call, {_outbox, :request, [_data, request]}}, acc, t0),
    do: line(t0, "  send on the wire: #{body_method(request.body)}", acc)

  defp handle({:trace, _pid, :call, {_outbox, :reconnect, [_data, reason]}}, acc, t0),
    do: line(t0, "  reconnect (#{reason_text(reason)})", acc)

  defp handle({:trace, _pid, :call, {_connection, :connect, [state]}}, acc, t0),
    do: line(t0, "connect to DC #{state.data.dc}", acc)

  defp handle({:trace, _pid, :call, {_connection, :move, [_state, {dc, _ip, _port}]}}, acc, t0),
    do: line(t0, "move to DC #{dc}", acc)

  defp handle(_other, acc, _t0), do: acc

  defp line(t0, text, acc) do
    elapsed = System.monotonic_time(:millisecond) - t0
    IO.puts("    [trace #{elapsed} ms] " <> text)
    acc
  end

  defp method(%{_: name, query: query}) when name in [:invokeWithLayer, :initConnection],
    do: "#{name}(#{method(query)})"

  defp method(%{_: name}), do: to_string(name)
  defp method(_other), do: "?"

  defp body_method(body) do
    decoded =
      body
      |> IO.iodata_to_binary()
      |> Telixir.TL.Api.decode()

    case decoded do
      {:ok, request} -> method(request)
      {:error, _reason} -> "(undecodable)"
    end
  end

  defp result({:ok, %{_: name}}), do: "ok #{name}"
  defp result({:ok, list}) when is_list(list), do: "ok list of #{length(list)}"
  defp result({:ok, value}) when is_boolean(value), do: "ok #{value}"
  defp result({:ok, _other}), do: "ok"

  defp result({:error, %Telixir.MTProto.Error{reason: {:rpc, code, message}}}),
    do: "#{code} #{message}"

  defp result({:error, %Telixir.MTProto.Error{reason: reason}}),
    do: "error #{reason_text(reason)}"

  defp result(_other), do: "?"

  # What reached the updates engine: constructor names and seq numbers only, never contents.
  defp engine_message({:bytes, body}) do
    decoded = Telixir.TL.Api.decode(body)
    "pushed " <> pushed(decoded)
  end

  defp engine_message({:result, object}), do: "request result " <> updates_text(object)
  defp engine_message({kind, _detail}) when is_atom(kind), do: to_string(kind)
  defp engine_message(kind) when is_atom(kind), do: to_string(kind)
  defp engine_message(_other), do: "?"

  defp pushed({:ok, object}), do: updates_text(object)
  defp pushed({:error, _reason}), do: "(undecodable)"

  defp updates_text(%{_: :updateShort, update: %{_: inner}}), do: "updateShort(#{inner})"

  defp updates_text(%{_: name, updates: updates} = container) when is_list(updates) do
    inner = Enum.map_join(updates, ", ", fn update -> to_string(update._) end)
    "#{name}(#{inner}) seq #{Map.get(container, :seq_start, "-")}..#{container.seq}"
  end

  defp updates_text(%{_: name}), do: to_string(name)
  defp updates_text(_other), do: "?"

  defp reason_text({kind, _detail}) when is_atom(kind), do: to_string(kind)
  defp reason_text(reason) when is_atom(reason), do: to_string(reason)
  defp reason_text(_reason), do: "other"
end

{:ok, _supervisor} =
  Supervisor.start_link([], strategy: :one_for_one, name: LiveLogin.Supervisor)

if "--trace" in System.argv(), do: LiveLogin.Trace.start()
IO.puts("Live login check against Telegram's production servers")

case LiveLogin.run() do
  :ok ->
    IO.puts("PASS")

  {:error, reason} ->
    IO.puts("FAIL: " <> reason)
    System.halt(1)
end
