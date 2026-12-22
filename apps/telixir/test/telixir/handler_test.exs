defmodule Telixir.HandlerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Telixir.Client.Handler.Crash
  alias Telixir.Client.Subscribers
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  doctest Telixir.Client.Handler.Crash

  defmodule Echo do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def init_chat(chat_id, %{test: test}) do
      send(test, {:init, chat_id})
      %{test: test, count: 0}
    end

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: "crash"}, _state), do: raise("secret text")
    def handle_message(%Telixir.Message{text: "exit"}, _state), do: exit(:secret)
    def handle_message(%Telixir.Message{text: "throw"}, _state), do: throw(:secret)
    def handle_message(%Telixir.Message{text: "odd"}, _state), do: :what

    def handle_message(%Telixir.Message{text: "sent"}, _state),
      do: {:ok, %Telixir.Message{id: 1, chat_id: 1}}

    def handle_message(%Telixir.Message{text: "failed"}, _state),
      do: {:error, %Telixir.Error{type: :flood_wait, message: "secret text"}}

    def handle_message(%Telixir.Message{text: "slow " <> ms} = message, state) do
      send(state.test, {:worker, message.chat_id, self()})
      wait = String.to_integer(ms)
      Process.sleep(wait)
      echo(message, state)
    end

    def handle_message(%Telixir.Message{} = message, state), do: echo(message, state)

    @impl Telixir.Handler
    def handle_edit(%Telixir.Message{} = message, state) do
      send(state.test, {:edit, message.chat_id, message.text})
      :ok
    end

    @impl Telixir.Handler
    def handle_update(%{_: name}, _entities, state) do
      send(state.test, {:update, name})
      :ok
    end

    defp echo(message, state) do
      send(state.test, {:message, message.chat_id, message.text, state.count})
      {:state, %{state | count: state.count + 1}}
    end
  end

  defmodule OnlyMessages do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, test) do
      send(test, {:only, message.chat_id, message.text, message.outgoing?})
      :ok
    end
  end

  defmodule SlowInit do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def init_chat(13, test) do
      Process.sleep(500)
      test
    end

    def init_chat(_chat_id, test), do: test

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{chat_id: chat_id}, test) do
      send(test, {:handled, chat_id, System.monotonic_time(:millisecond)})
      :ok
    end
  end

  defmodule BadInit do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def init_chat(13, _test), do: raise("no state for 13")
    def init_chat(_chat_id, test), do: test

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{chat_id: chat_id}, test) do
      send(test, {:bad_init, chat_id})
      :ok
    end
  end

  defmodule Picky do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{text: "known"} = message, test) do
      send(test, {:picky, message.chat_id, message.text})
      :ok
    end
  end

  defmodule ThrowInit do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def init_chat(13, _test), do: throw(:secret_state)
    def init_chat(_chat_id, test), do: test

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{chat_id: chat_id}, test) do
      send(test, {:throw_init, chat_id})
      :ok
    end
  end

  defmodule Deletions do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, test) do
      send(test, {:message, message.chat_id, message.id})
      :ok
    end

    @impl Telixir.Handler
    def handle_delete(%Telixir.Deleted{} = deleted, test) do
      send(test, {:deleted, deleted.chat_id, Enum.sort(deleted.message_ids)})
      :ok
    end
  end

  defmodule MemberChanges do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_member(%Telixir.MemberUpdate{} = update, test) do
      send(test, {:member, update.chat_id, update.user_id, update.change, update.user})
      :ok
    end
  end

  describe "member changes" do
    test "go typed to the lane of their chat; without handle_member, to handle_update" do
      client = start_handler(MemberChanges)
      ana = FakeTelegram.directory_user(7, first_name: "Ana")

      joined = %{
        _: :updateChannelParticipant,
        channel_id: 5,
        user_id: 7,
        actor_id: 7,
        date: 1_700_000_000,
        qts: 1,
        new_participant: %{_: :channelParticipant, user_id: 7, date: 1_700_000_000}
      }

      promoted = %{
        _: :updateChatParticipant,
        chat_id: 3,
        user_id: 8,
        actor_id: 42,
        date: 1_700_000_000,
        qts: 2,
        prev_participant: %{_: :chatParticipant, user_id: 8, inviter_id: 42, date: 0},
        new_participant: %{_: :chatParticipantAdmin, user_id: 8, inviter_id: 42, date: 0}
      }

      Subscribers.deliver(client, [
        {joined, %{users: [ana], chats: []}},
        {promoted, %{users: [], chats: []}}
      ])

      assert_receive {:member, -1_000_000_000_005, 7, :joined, %Telixir.User{first_name: "Ana"}},
                     1_000

      assert_receive {:member, -3, 8, :promoted, nil}, 1_000

      echo = start_handler(Echo)
      deliver(echo, [joined])
      assert_receive {:update, :updateChannelParticipant}, 1_000
    end
  end

  describe "deletions" do
    test "go to the chat of messages the handler saw, after them; others to :global" do
      client = start_handler(Deletions)
      [a, b, c] = [new(1, "a"), new(2, "b"), new(1, "c", out: true)]
      ids = Enum.map([a, b, c], & &1.message.id)
      [id_a, id_b, id_c] = ids
      deliver(client, [a, b, c, deletion([999 | ids])])

      assert_receive {:message, 1, ^id_a}, 1_000
      assert_receive {:deleted, 1, deleted_in_1}, 1_000
      assert deleted_in_1 == Enum.sort([id_a, id_c])
      assert_receive {:deleted, 2, [^id_b]}, 1_000
      assert_receive {:deleted, nil, [999]}, 1_000

      deliver(client, [deletion([id_a])])
      assert_receive {:deleted, nil, [^id_a]}, 1_000
    end

    test "channels say their chat; :recent_messages bounds the memory" do
      client = start_handler(Deletions, recent_messages: 1)
      [a, b] = [new(1, "a"), new(2, "b")]

      channel = %{
        _: :updateDeleteChannelMessages,
        channel_id: 5,
        messages: [3],
        pts: 0,
        pts_count: 1
      }

      deliver(client, [a, b, deletion([a.message.id, b.message.id]), channel])

      id_a = a.message.id
      id_b = b.message.id
      assert_receive {:deleted, nil, [^id_a]}, 1_000
      assert_receive {:deleted, 2, [^id_b]}, 1_000
      assert_receive {:deleted, -1_000_000_000_005, [3]}, 1_000

      off = start_handler(Deletions, recent_messages: 0)
      deliver(off, [a, deletion([id_a])])
      assert_receive {:deleted, nil, [^id_a]}, 1_000
    end
  end

  describe "routing" do
    test "a chat's updates run in order; chats run at the same time; state is per chat" do
      client = start_handler(Echo)

      deliver(client, [new(1, "slow 300"), new(1, "a"), new(2, "b"), new(2, "c")])

      assert_receive {:message, 2, "b", 0}, 1_000
      assert_receive {:message, 2, "c", 1}, 1_000
      refute_received {:message, 1, _text, _count}
      assert_receive {:message, 1, "slow 300", 0}, 1_000
      assert_receive {:message, 1, "a", 1}, 1_000
      assert_received {:init, 1}
      assert_received {:init, 2}
    end

    test "edits are typed; other updates go to handle_update in one lane" do
      client = start_handler(Echo)
      typing = %{_: :updateUserTyping, user_id: 7, action: %{_: :sendMessageTypingAction}}

      deliver(client, [edit(1, "fixed"), typing, %{_: :updateDeleteMessages, messages: [1]}])

      assert_receive {:edit, 1, "fixed"}, 1_000
      assert_receive {:update, :updateUserTyping}, 1_000
      assert_receive {:update, :updateDeleteMessages}, 1_000
      assert_received {:init, :global}
    end

    test "only the callbacks a handler has: the rest is skipped" do
      client = start_handler(OnlyMessages)
      deliver(client, [edit(1, "fixed"), %{_: :updateUserTyping, user_id: 7}, new(3, "hi")])
      assert_receive {:only, 3, "hi", false}, 1_000
      refute_receive {:only, _chat, _text, _out}, 100
    end

    test "your own messages: skipped by default, included, or alone" do
      skip = start_handler(OnlyMessages, outgoing: false)
      deliver(skip, [new(5, "mine", out: true), new(5, "theirs")])
      assert_receive {:only, 5, "theirs", false}, 1_000
      refute_receive {:only, 5, "mine", _out}, 100

      all = start_handler(OnlyMessages, outgoing: true)
      deliver(all, [new(5, "mine", out: true), new(5, "theirs")])
      assert_receive {:only, 5, "mine", true}, 1_000
      assert_receive {:only, 5, "theirs", false}, 1_000

      only = start_handler(OnlyMessages, outgoing: :only)
      deliver(only, [new(5, "theirs"), new(5, "mine", out: true)])
      assert_receive {:only, 5, "mine", true}, 1_000
      refute_receive {:only, 5, "theirs", _out}, 100
    end
  end

  describe "failures and limits" do
    test "a callback that raises or exits is logged without content; the chat goes on" do
      client = start_handler(Echo)
      :ok = TelemetryCapture.attach(client)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "x"), new(1, "crash"), new(1, "y"), new(1, "exit"), new(1, "z")])

          assert_receive {:message, 1, "x", 0}, 1_000
          assert_receive {:message, 1, "y", 0}, 1_000
          assert_receive {:message, 1, "z", 0}, 1_000
        end)

      assert log =~ "crashed on updateNewMessage in a chat: ** (RuntimeError)"
      assert log =~ "** (exit)"
      refute log =~ "secret text"
      # The chat's id is a person's: only the telemetry event has it.
      refute log =~ "chat 1"

      assert_received {:telemetry, [:telixir, :handler, :exception], %{system_time: _time},
                       raised}

      assert %{
               handler: Echo,
               chat: 1,
               callback: :handle_message,
               update: :updateNewMessage,
               kind: :error,
               error: RuntimeError,
               stacktrace: [{Echo, :handle_message, 2, _location} | _rest]
             } = raised

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{kind: :exit, error: :exit}}

      refute inspect(raised) =~ "secret"
      assert_received {:init, 1}
      assert_received {:init, 1}
      assert_received {:init, 1}
    end

    test "a FunctionClauseError in a callback reports arity, not arguments" do
      client = start_handler(Picky)
      :ok = TelemetryCapture.attach(client)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "secret-arg"), new(1, "known")])
          assert_receive {:picky, 1, "known"}, 1_000
        end)

      assert log =~ "crashed on updateNewMessage in a chat: ** (FunctionClauseError)"
      refute log =~ "secret-arg"

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{kind: :error, error: FunctionClauseError, stacktrace: stack}}

      assert [{Picky, :handle_message, 2, _location} | _rest] = stack
      assert Enum.all?(stack, &arity_frame?/1)
      refute inspect(stack, limit: :infinity) =~ "secret-arg"
    end

    test "a callback or init_chat/2 that throws is logged as a throw, without content" do
      client = start_handler(Echo)
      :ok = TelemetryCapture.attach(client)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "throw"), new(1, "after")])
          assert_receive {:message, 1, "after", 0}, 1_000
        end)

      assert log =~ "crashed on updateNewMessage in a chat: ** (throw)"
      refute log =~ "secret text"

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{kind: :throw, error: :throw, callback: :handle_message}}

      other = {:handler_test, make_ref()}
      start_supervised!({ThrowInit, client: other, arg: self()})
      :ok = TelemetryCapture.attach(other)

      init_log =
        capture_log(fn ->
          deliver(other, [new(13, "lost"), new(14, "kept")])
          assert_receive {:throw_init, 14}, 1_000
          refute_receive {:throw_init, 13}, 100
        end)

      assert init_log =~ "a chat couldn't start (throw in init_chat/2)"
      refute init_log =~ "secret_state"

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{kind: :throw, error: :throw, callback: :init_chat, chat: 13}}
    end

    test "crash_details: the exception's message in the log and the telemetry" do
      client = start_handler(Echo, crash_details: true)
      :ok = TelemetryCapture.attach(client)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "crash"), new(1, "y")])
          assert_receive {:message, 1, "y", _count}, 1_000
        end)

      assert log =~ "** (RuntimeError) secret text"
      assert log =~ "in chat 1: "
      refute log =~ "content not logged"

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{message: "secret text"}}

      assert_raise ArgumentError, ~r/crash_details/, fn ->
        start_handler(Echo, crash_details: :yes)
      end
    end

    test "an odd return value keeps the state, with a warning" do
      client = start_handler(Echo)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "a"), new(1, "odd"), new(1, "b")])
          assert_receive {:message, 1, "b", 1}, 1_000
        end)

      assert log =~ "for updateNewMessage in a chat returned something other than"
      refute log =~ "chat 1"
    end

    test "{:ok, _} from a send keeps the state; {:error, _} too, with a warning" do
      client = start_handler(Echo)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "a"), new(1, "sent"), new(1, "failed"), new(1, "b")])
          assert_receive {:message, 1, "b", 1}, 1_000
        end)

      assert log =~ "in a chat returned {:error, %Telixir.Error{type: :flood_wait}}"
      refute log =~ "chat 1"
      refute log =~ "secret text"
      refute log =~ "something other than"
    end

    test "at most max_queue updates wait per chat; one warning per burst" do
      client = start_handler(Echo, max_queue: 2)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "slow 200") | Enum.map(1..5, &new(1, "m#{&1}"))])
          assert_receive {:message, 1, "slow 200", 0}, 1_000
          assert_receive {:message, 1, "m1", 1}, 1_000
          assert_receive {:message, 1, "m2", 2}, 1_000
          refute_receive {:message, 1, _text, _count}, 200
        end)

      assert [_one] = Regex.scan(~r/dropping new ones/, log)
      assert log =~ "2 updates wait in a chat; dropping new ones (updateNewMessage first)"
    end

    test "with crash_details: true, the router's lines name the chat too" do
      client = start_handler(Echo, max_queue: 2, crash_details: true)

      log =
        capture_log(fn ->
          deliver(client, [new(7, "slow 200") | Enum.map(1..4, &new(7, "m#{&1}"))])
          assert_receive {:message, 7, "m2", 2}, 1_000
        end)

      assert log =~ "2 updates wait in chat 7; dropping new ones"
    end

    test "how a log line names a chat" do
      quiet = %{crash_details: false}
      detailed = %{crash_details: true}
      assert Crash.chat(quiet, :global) == "the global chat"
      assert Crash.chat(detailed, :global) == "the global chat"
      assert Crash.chat(quiet, -1_001_234_567_890) == "a chat"
      assert Crash.chat(detailed, -1_001_234_567_890) == "chat -1001234567890"
    end

    test "a worker killed mid-update loses that update only" do
      client = start_handler(Echo)

      log =
        capture_log(fn ->
          deliver(client, [new(1, "slow 1000"), new(1, "after")])
          assert_receive {:worker, 1, worker}, 1_000
          Process.exit(worker, :kill)
          assert_receive {:message, 1, "after", 0}, 1_000
        end)

      assert log =~ "the worker of a chat stopped (:killed); the update it was running is lost"
      refute log =~ "chat 1"
    end

    test "an idle chat's worker stops, and its state with it" do
      client = start_handler(Echo, idle_timeout: 50)
      deliver(client, [new(1, "a")])
      assert_receive {:message, 1, "a", 0}, 1_000
      Process.sleep(200)
      deliver(client, [new(1, "b")])
      assert_receive {:message, 1, "b", 0}, 1_000
      assert_received {:init, 1}
      assert_received {:init, 1}
    end

    test "an update before idle_timeout keeps the worker and its state" do
      client = start_handler(Echo, idle_timeout: 500)
      deliver(client, [new(1, "slow 0")])
      assert_receive {:worker, 1, worker}, 1_000
      assert_receive {:message, 1, "slow 0", 0}, 1_000
      Process.sleep(50)
      deliver(client, [new(1, "slow 0")])
      assert_receive {:worker, 1, ^worker}, 1_000
      assert_receive {:message, 1, "slow 0", 1}, 1_000
      assert_received {:init, 1}
      refute_received {:init, 1}
    end

    test "with idle_timeout: :infinity the settled worker sets no idle timer" do
      client = start_handler(Echo, idle_timeout: :infinity)
      deliver(client, [new(2, "slow 0")])
      assert_receive {:worker, 2, worker}, 1_000
      assert_receive {:message, 2, "slow 0", 0}, 1_000

      # The settle period ending at once, as its timeout would.
      send(worker, :timeout)
      assert %{idle: nil} = :sys.get_state(worker)
      assert Process.alive?(worker)

      deliver(client, [new(2, "slow 0")])
      assert_receive {:worker, 2, ^worker}, 1_000
      assert_receive {:message, 2, "slow 0", 1}, 1_000
    end

    test "a chat whose init_chat/2 fails is skipped; others run; start_link/1 works too" do
      client = {:handler_test, make_ref()}
      {:ok, handler} = BadInit.start_link(client: client, arg: self())
      :ok = TelemetryCapture.attach(client)

      log =
        capture_log(fn ->
          deliver(client, [new(13, "lost"), new(14, "kept")])
          assert_receive {:bad_init, 14}, 1_000
          refute_receive {:bad_init, 13}, 100
        end)

      assert log =~ "a chat couldn't start (RuntimeError in init_chat/2)"
      refute log =~ "no state for 13"

      assert_received {:telemetry, [:telixir, :handler, :exception], _measurements,
                       %{handler: BadInit, chat: 13, callback: :init_chat, update: nil}}

      send(handler, :unrelated)
      assert Process.alive?(handler)
      GenServer.stop(handler)
    end

    test "options are checked" do
      assert_raise ArgumentError, ~r/missing option :client/, fn -> Echo.child_spec([]) end

      assert_raise ArgumentError, ~r/invalid :outgoing/, fn ->
        Echo.child_spec(client: :c, outgoing: :no)
      end

      assert_raise ArgumentError, ~r/invalid :idle_timeout/, fn ->
        Echo.child_spec(client: :c, idle_timeout: -1)
      end

      assert_raise ArgumentError, ~r/invalid :max_queue/, fn ->
        Echo.child_spec(client: :c, max_queue: 0)
      end

      assert_raise ArgumentError, ~r/invalid :recent_messages/, fn ->
        Echo.child_spec(client: :c, recent_messages: -1)
      end

      assert_raise ArgumentError, ~r/unknown keys \[:clinet\]/, fn ->
        Echo.child_spec(clinet: :c)
      end

      assert %{id: {Echo, :c}} = Echo.child_spec(client: :c, idle_timeout: :infinity)
    end
  end

  describe "slow starts" do
    test "a slow init_chat/2 holds up its own chat only" do
      client = {:handler_test, make_ref()}
      start_supervised!({SlowInit, client: client, arg: self()})
      started = System.monotonic_time(:millisecond)
      deliver(client, [new(13, "slow"), new(14, "fast")])

      assert_receive {:handled, 14, fast}, 1_000
      assert fast - started < 300
      assert_receive {:handled, 13, slow}, 2_000
      assert slow - started >= 500
    end
  end

  describe "with a client" do
    @phone "+99966 2 1234"

    test "your own sends reach a handler that wants them" do
      fake =
        FakeTelegram.start(
          accounts: %{@phone => %{id: 42, password: nil}},
          directory: [FakeTelegram.directory_user(7, username: "ana")]
        )

      name = {:handler_client, make_ref()}

      opts = [
        name: name,
        api_id: 1,
        api_hash: "test-hash",
        test: true,
        dc: {2, {127, 0, 0, 1}, fake.port},
        rsa_keys: [FakeServer.rsa().public]
      ]

      start_supervised!({Telixir, opts}, id: name)
      {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
      start_supervised!({OnlyMessages, client: name, arg: self(), outgoing: :only})
      :ok = await_sync(name)

      {:ok, _sent} = Telixir.send_message(name, "@ana", "Viewing at 15:00?")
      assert_receive {:only, 7, "Viewing at 15:00?", true}, 2_000
    end

    test "pushed messages arrive typed, with their sender; Saved Messages are yours" do
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      name = {:handler_client, make_ref()}

      opts = [
        name: name,
        api_id: 1,
        api_hash: "test-hash",
        test: true,
        dc: {2, {127, 0, 0, 1}, fake.port},
        rsa_keys: [FakeServer.rsa().public]
      ]

      start_supervised!({Telixir, opts}, id: name)
      {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
      start_supervised!({OnlyMessages, client: name, arg: self()})
      :ok = await_sync(name)

      ana = Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana")
      push(fake, [update(new(7, "hello"), 1)], [ana])
      push(fake, [update(new(42, "note to self"), 2)], [])

      assert_receive {:only, 7, "hello", false}, 2_000
      refute_receive {:only, 42, _text, _out}, 300
    end
  end

  # The engine drops pushed updates until it has fetched where it starts (updates.getState).
  defp await_sync(name, attempts \\ 200) do
    [{engine, _peers}] = Registry.lookup(Telixir.Client.Registry, {:telixir_updates, name})

    cond do
      :sys.get_state(engine).sync != nil -> :ok
      attempts == 0 -> flunk("the updates engine never synced")
      true -> Process.sleep(10) && await_sync(name, attempts - 1)
    end
  end

  defp arity_frame?({_module, _function, arity, _location}), do: is_integer(arity)
  defp arity_frame?(_frame), do: false

  defp push(fake, updates, users) do
    FakeTelegram.push_updates(fake, %{
      _: :updates,
      updates: updates,
      users: users,
      chats: [],
      date: 0,
      seq: 0
    })
  end

  defp update(new, pts), do: %{new | pts: pts}

  defp start_handler(module, opts \\ []) do
    client = {:handler_test, make_ref()}
    arg = if module == Echo, do: %{test: self()}, else: self()
    start_supervised!({module, [client: client, arg: arg] ++ opts})
    client
  end

  defp deliver(client, updates) do
    Subscribers.deliver(client, Enum.map(updates, &{&1, %{users: [], chats: []}}))
  end

  defp new(chat, text, opts \\ []) do
    message =
      Defaults.object(:message,
        id: System.unique_integer([:positive]),
        peer_id: %{_: :peerUser, user_id: chat},
        message: text,
        out: Keyword.get(opts, :out, false)
      )

    %{_: :updateNewMessage, message: message, pts: 0, pts_count: 1}
  end

  defp edit(chat, text), do: %{new(chat, text) | _: :updateEditMessage}

  defp deletion(ids),
    do: %{_: :updateDeleteMessages, messages: ids, pts: 0, pts_count: length(ids)}
end
