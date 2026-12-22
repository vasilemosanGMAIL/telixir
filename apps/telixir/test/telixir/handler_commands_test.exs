defmodule Telixir.HandlerCommandsTest do
  # handle_command/4, the :rate_limit option and handle_limited/2, in telixir itself: the
  # telixir_test suite runs them on the fake too, but this app's coverage only counts these.
  use ExUnit.Case, async: true

  alias Telixir.Client.Subscribers
  alias Telixir.MTProto.FakeServer
  alias Telixir.TL.Defaults

  defmodule Commander do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_command(command, args, %Telixir.Message{} = message, test) do
      send(test, {:command, command, args, message.chat_id})
      :ok
    end

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, test) do
      send(test, {:message, message.text})
      :ok
    end
  end

  defmodule CommandsOnly do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_command(command, _args, _message, test) do
      send(test, {:command, command})
      :ok
    end
  end

  defmodule Limited do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, test) do
      send(test, {:message, message.chat_id, message.text})
      :ok
    end

    @impl Telixir.Handler
    def handle_callback(%Telixir.Callback{} = callback, test) do
      send(test, {:callback, callback.data})
      :ok
    end

    @impl Telixir.Handler
    def handle_delete(%Telixir.Deleted{} = deleted, test) do
      send(test, {:deleted, deleted.message_ids})
      :ok
    end

    @impl Telixir.Handler
    def handle_limited(%Telixir.Message{} = message, test),
      do: send(test, {:limited, message.text})

    def handle_limited(%Telixir.Callback{} = callback, test),
      do: send(test, {:limited, callback.data})
  end

  defmodule QuietLimited do
    @moduledoc false
    use Telixir.Handler

    @impl Telixir.Handler
    def handle_message(%Telixir.Message{} = message, test) do
      send(test, {:message, message.text})
      :ok
    end
  end

  describe "commands" do
    test "this bot's commands reach handle_command, with their arguments; the rest don't" do
      client = start_handler(Commander)
      deliver(client, [new(1, "/start"), new(1, "/offer  3 rooms "), new(1, "hello")])

      assert_receive {:command, "start", "", 1}
      assert_receive {:command, "offer", "3 rooms", 1}
      assert_receive {:message, "hello"}
      refute_received {:message, "/start"}
    end

    test "with no handle_message, plain text is skipped and commands still arrive" do
      client = start_handler(CommandsOnly)
      deliver(client, [new(1, "hello"), new(1, "/help")])

      assert_receive {:command, "help"}
      refute_received {:command, _other}
    end

    test "a command for another bot goes to handle_message: the username is this account's" do
      name = logged_in_client()
      start_supervised!({Commander, client: name, arg: self()})
      deliver(name, [new(1, "/start@other_bot"), new(1, "/start")])

      assert_receive {:message, "/start@other_bot"}
      assert_receive {:command, "start", "", 1}
    end
  end

  describe "rate limit" do
    test "past the limit, a sender's messages and presses go to handle_limited" do
      client = start_handler(Limited, rate_limit: {2, 60_000})

      deliver(client, [new(1, "a"), new(1, "b"), new(1, "c"), new(2, "other sender")])
      assert_receive {:message, 1, "a"}
      assert_receive {:message, 1, "b"}
      assert_receive {:limited, "c"}
      assert_receive {:message, 2, "other sender"}

      deliver(client, [press(5, "p1"), press(5, "p2"), press(5, "p3")])
      assert_receive {:callback, "p1"}
      assert_receive {:callback, "p2"}
      assert_receive {:limited, "p3"}

      # A deletion has no sender: never limited.
      deliver(client, [deletion([10]), deletion([11]), deletion([12])])
      assert_receive {:deleted, [10]}
      assert_receive {:deleted, [11]}
      assert_receive {:deleted, [12]}
    end

    test "with no handle_limited, what's over the limit is skipped" do
      client = start_handler(QuietLimited, rate_limit: {1, 60_000})
      deliver(client, [new(1, "first"), new(1, "second"), new(2, "else")])

      assert_receive {:message, "first"}
      assert_receive {:message, "else"}
      refute_received {:message, "second"}
    end
  end

  describe "max_chats" do
    test "past the limit, new chats are skipped with one warning; a stopped worker frees a place" do
      client = {:handler_commands_test, make_ref()}
      opts = [client: client, arg: self(), max_chats: 2, idle_timeout: 500]
      router = start_supervised!({QuietLimited, opts})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          deliver(client, [new(1, "one"), new(2, "two"), new(3, "three"), new(4, "four")])
          assert_receive {:message, "one"}
          assert_receive {:message, "two"}
          # The router answers once it's done with all four, its warning included.
          _state = :sys.get_state(router)
          refute_receive {:message, "three"}
          refute_received {:message, "four"}
        end)

      assert [_one] = Regex.scan(~r/2 chats have a worker \(:max_chats\)/, log)
      refute log =~ "three"

      # Once the idle workers stop, chat 3 gets a place.
      assert eventually_handled(client, 3, "again", 50)
    end

    test "checks the option" do
      for bad <- [0, -1, :lots] do
        assert_raise ArgumentError, ~r/invalid :max_chats/, fn ->
          start_handler(QuietLimited, max_chats: bad)
        end
      end
    end
  end

  # Sent until a worker takes it: skipped while every place is taken.
  defp eventually_handled(_client, _chat, _text, 0), do: false

  defp eventually_handled(client, chat, text, tries) do
    deliver(client, [new(chat, text)])

    receive do
      {:message, ^text} -> true
    after
      100 -> eventually_handled(client, chat, text, tries - 1)
    end
  end

  defp start_handler(module, opts \\ []) do
    client = {:handler_commands_test, make_ref()}
    start_supervised!({module, [client: client, arg: self()] ++ opts})
    client
  end

  defp logged_in_client do
    phone = "+99966 2 1234"
    fake = FakeTelegram.start(accounts: %{phone => %{id: 42, password: nil}})
    name = {:handler_commands_client, make_ref()}

    opts = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    start_supervised!({Telixir, opts}, id: name)
    {:ok, _user} = Telixir.login(name, phone: phone, code: "22222")
    name
  end

  defp deliver(client, updates) do
    Subscribers.deliver(client, Enum.map(updates, &{&1, %{users: [], chats: []}}))
  end

  defp new(chat, text) do
    message =
      Defaults.object(:message,
        id: System.unique_integer([:positive]),
        peer_id: %{_: :peerUser, user_id: chat},
        message: text
      )

    %{_: :updateNewMessage, message: message, pts: 0, pts_count: 1}
  end

  defp press(user_id, data) do
    %{
      _: :updateBotCallbackQuery,
      query_id: System.unique_integer([:positive]),
      user_id: user_id,
      peer: %{_: :peerUser, user_id: user_id},
      msg_id: 1,
      chat_instance: 1,
      data: data
    }
  end

  defp deletion(ids),
    do: %{_: :updateDeleteMessages, messages: ids, pts: 0, pts_count: length(ids)}
end
