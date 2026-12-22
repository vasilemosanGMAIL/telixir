defmodule Telixir.ErrorsTest do
  # Error handling of Telixir.invoke/3 and the calls built on it: what's retried, how long it
  # waits,
  # what comes back. Unit tests on Telixir.Error, then integration tests against FakeTelegram over
  # TCP (real MTProto encryption, sessions and the client's recovery).
  use ExUnit.Case, async: true

  alias Telixir.Client.Config
  alias Telixir.MTProto.FakeServer

  @phone "+99966 2 1234"
  @method :"help.getNearestDc"
  @request %{_: :"help.getNearestDc"}

  describe "Telixir.Error, from Telegram's answers" do
    test "flood waits, premium included, carry their seconds" do
      assert %Telixir.Error{type: :flood_wait, value: 30, code: 420} =
               Telixir.Error.from_rpc(420, "FLOOD_WAIT_30")

      assert %Telixir.Error{type: :flood_premium_wait, value: 5, code: 420} =
               Telixir.Error.from_rpc(420, "FLOOD_PREMIUM_WAIT_5")
    end

    test "server errors keep their code and text" do
      for {code, text} <- [{500, "INTERNAL"}, {-500, "No workers running"}, {-503, "Timeout"}] do
        error = Telixir.Error.from_rpc(code, text)
        assert %Telixir.Error{code: ^code, message: ^text} = error
        assert Telixir.Error.server_error?(error)
        refute Telixir.Error.logged_out?(error)
      end
    end

    test "errors of the request itself aren't server errors" do
      for {code, text} <- [
            {400, "PEER_ID_INVALID"},
            {403, "CHAT_WRITE_FORBIDDEN"},
            {420, "FLOOD_WAIT_3"},
            {401, "AUTH_KEY_UNREGISTERED"},
            {500, "AUTH_RESTART"}
          ] do
        error = Telixir.Error.from_rpc(code, text)
        refute Telixir.Error.server_error?(error), text
      end

      timeout = Telixir.Error.new(:timeout, "no answer")
      refute Telixir.Error.server_error?(timeout)
    end

    test "a flood wait without seconds still reads as a sentence" do
      error = %Telixir.Error{type: :flood_wait, code: 420, message: "FLOOD_WAIT", value: nil}
      message = Exception.message(error)
      assert message =~ "(FLOOD_WAIT)"
      refute message =~ "wait  s"
      refute message =~ "nil"
    end

    test "MTProto timeouts and a full session map to their own types" do
      timeout = Telixir.MTProto.Error.new(:timeout)
      overloaded = Telixir.MTProto.Error.new(:overloaded)

      assert %Telixir.Error{type: :timeout, code: nil} =
               mapped = Telixir.Error.from_mtproto(timeout)

      assert %Telixir.Error{type: :overloaded, code: nil} = Telixir.Error.from_mtproto(overloaded)
      refute Telixir.Error.server_error?(mapped)
    end

    test "every type the library returns is documented; messages are sentences" do
      {:docs_v1, _anno, :elixir, _format, %{"en" => doc}, _meta, _docs} =
        Code.fetch_docs(Telixir.Error)

      library = [:network, :timeout, :unauthorized, :peer_unknown, :wait_pending, :rpc_error]
      assert Enum.all?(library, &(&1 in Telixir.Error.types()))

      for type <- Telixir.Error.types(),
          type not in [:rpc_error],
          not rpc_type?(type),
          do: assert(doc =~ "`#{inspect(type)}`", "#{inspect(type)} isn't in the table")

      assert message(400, "MESSAGE_NOT_MODIFIED") ==
               "the edit changes nothing (MESSAGE_NOT_MODIFIED)"

      assert message(400, "CHANNEL_INVALID") ==
               "Telegram refused the request (CHANNEL_INVALID)"

      assert message(420, "SLOWMODE_WAIT_10") ==
               "the chat's slow mode: wait 10 s (SLOWMODE_WAIT_10)"

      assert %Telixir.Error{type: :method_not_faked} =
               Telixir.Error.from_rpc(400, "METHOD_NOT_FAKED")
    end

    test ":server_error_backoff is checked like the other options" do
      opts = [name: :errors_options, api_id: 1, api_hash: "h"]

      assert %Config{server_error_backoff: 1_000} =
               Config.new!(opts)

      assert %Config{server_error_backoff: 0} =
               Config.new!([server_error_backoff: 0] ++ opts)

      assert_raise ArgumentError, ~r/:server_error_backoff.*non-negative integer \(ms\)/, fn ->
        Config.new!([server_error_backoff: -1] ++ opts)
      end
    end
  end

  describe "server errors (500, -500, -503)" do
    test "are retried after the backoff, then the answer comes back" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 50)
      FakeTelegram.fail(fake.state, @method, [{500, "INTERNAL"}])

      {elapsed, result} = timed(fn -> Telixir.invoke(client, @request) end)
      assert {:ok, %{_: :nearestDc}} = result
      assert attempts(fake) == 2
      assert elapsed >= 50
    end

    test "the second retry waits twice as long" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 40)
      FakeTelegram.fail(fake.state, @method, [{-503, "Timeout"}, {-500, "No workers running"}])

      {elapsed, result} = timed(fn -> Telixir.invoke(client, @request) end)
      assert {:ok, %{_: :nearestDc}} = result
      assert attempts(fake) == 3
      assert elapsed >= 40 + 80
    end

    test "after two retries, the error comes back" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 0)
      FakeTelegram.fail(fake.state, @method, List.duplicate({500, "INTERNAL"}, 3))

      assert {:error, %Telixir.Error{code: 500, message: "INTERNAL"}} =
               Telixir.invoke(client, @request)

      assert attempts(fake) == 3
    end

    test "a backoff longer than the call's time left returns the error at once" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 5_000)
      FakeTelegram.fail(fake.state, @method, [{500, "INTERNAL"}])

      {elapsed, result} = timed(fn -> Telixir.invoke(client, @request, timeout: 1_000) end)
      assert {:error, %Telixir.Error{code: 500}} = result
      assert attempts(fake) == 1
      assert elapsed < 1_000
    end

    test "AUTH_RESTART is a 500 that isn't retried" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 0)
      FakeTelegram.fail(fake.state, @method, [{500, "AUTH_RESTART"}])

      assert {:error, %Telixir.Error{type: :auth_restart, code: 500}} =
               Telixir.invoke(client, @request)

      assert attempts(fake) == 1
    end

    test "a message sent again keeps its random_id, so Telegram sends it once" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 0, login: true)
      FakeTelegram.fail(fake.state, :"messages.sendMessage", [{500, "RPC_CALL_FAIL"}])

      assert {:ok, %Telixir.Message{text: "Viewing at 15:00?"}} =
               Telixir.send_message(client, "@ana", "Viewing at 15:00?")

      assert [%{random_id: id}, %{random_id: id}] = FakeTelegram.sent(fake)
    end
  end

  describe "flood waits" do
    test "FLOOD_PREMIUM_WAIT is slept through like FLOOD_WAIT, up to the threshold" do
      %{client: client, fake: fake} = setup_client(flood_sleep_threshold: 1)
      FakeTelegram.fail(fake.state, @method, [{420, "FLOOD_PREMIUM_WAIT_1"}])

      {elapsed, result} = timed(fn -> Telixir.invoke(client, @request) end)
      assert {:ok, %{_: :nearestDc}} = result
      assert elapsed >= 1_000

      FakeTelegram.fail(fake.state, @method, [{420, "FLOOD_PREMIUM_WAIT_30"}])

      assert {:error, %Telixir.Error{type: :flood_premium_wait, value: 30}} =
               Telixir.invoke(client, @request)
    end

    test "a flood wait longer than the call's time left comes back at once" do
      %{client: client, fake: fake} = setup_client(flood_sleep_threshold: 60)
      FakeTelegram.fail(fake.state, @method, [{420, "FLOOD_PREMIUM_WAIT_5"}])

      {elapsed, result} = timed(fn -> Telixir.invoke(client, @request, timeout: 1_000) end)
      assert {:error, %Telixir.Error{type: :flood_premium_wait}} = result
      assert elapsed < 1_000
    end
  end

  describe "telemetry" do
    test "a call is a span; each retry is an event with its reason and wait" do
      %{client: client, fake: fake} =
        setup_client(server_error_backoff: 0, flood_sleep_threshold: 0)

      :ok = TelemetryCapture.attach(client)
      FakeTelegram.fail(fake.state, @method, [{420, "FLOOD_WAIT_0"}, {500, "INTERNAL"}])
      assert {:ok, %{_: :nearestDc}} = Telixir.invoke(client, @request)

      assert_received {:telemetry, [:telixir, :request, :start], %{system_time: _time},
                       %{client: ^client, dc: 2, method: @method}}

      assert_received {:telemetry, [:telixir, :request, :retry], %{wait: 0},
                       %{reason: :flood_wait, error: :flood_wait, method: @method, dc: 2}}

      assert_received {:telemetry, [:telixir, :request, :retry], %{wait: 0},
                       %{reason: :server_error, method: @method}}

      assert_received {:telemetry, [:telixir, :request, :stop], %{duration: duration},
                       %{result: :ok, error: nil, method: @method}}

      assert duration > 0

      FakeTelegram.fail(fake.state, @method, [{400, "PEER_ID_INVALID"}])
      assert {:error, %Telixir.Error{type: type}} = Telixir.invoke(client, @request)

      assert_received {:telemetry, [:telixir, :request, :stop], _measurements,
                       %{result: :error, error: ^type}}

      refute_received {:telemetry, [:telixir, :request, :retry], _measurements, _meta}
    end

    test "a field of the wrong type raises, and neither the error nor the event shows its value" do
      %{client: client} = setup_client([])
      :ok = TelemetryCapture.attach(client)
      request = %{_: :"contacts.resolvePhone", phone: 999_661_234_567}

      error = assert_raise ArgumentError, fn -> Telixir.invoke(client, request) end
      assert error.message =~ "can't encode :\"contacts.resolvePhone\""

      assert_received {:telemetry, [:telixir, :request, :exception], _measurements,
                       %{kind: :error, reason: reason, stacktrace: stack}}

      shown = Exception.format(:error, reason, stack)
      assert shown =~ "values aren't shown"
      refute shown =~ "999661234567"
    end
  end

  describe "what isn't retried" do
    test "an error of the request comes back after one attempt" do
      %{client: client, fake: fake} = setup_client(server_error_backoff: 0)

      for {code, text} <- [{400, "PEER_ID_INVALID"}, {403, "CHAT_WRITE_FORBIDDEN"}] do
        FakeTelegram.fail(fake.state, @method, [{code, text}])

        assert {:error, %Telixir.Error{code: ^code, message: ^text}} =
                 Telixir.invoke(client, @request)
      end

      assert attempts(fake) == 2
    end

    test "different recoverable errors share the two retries" do
      %{client: client, fake: fake} =
        setup_client(server_error_backoff: 0, flood_sleep_threshold: 0)

      errors = [{420, "FLOOD_WAIT_0"}, {500, "INTERNAL"}, {420, "FLOOD_PREMIUM_WAIT_0"}]
      FakeTelegram.fail(fake.state, @method, errors)

      assert {:error, %Telixir.Error{type: :flood_premium_wait}} =
               Telixir.invoke(client, @request)

      assert attempts(fake) == 3
    end
  end

  defp setup_client(opts) do
    {login?, extra} = Keyword.pop(opts, :login, false)

    fake =
      FakeTelegram.start(
        accounts: %{@phone => %{id: 42, password: nil}},
        directory: [FakeTelegram.directory_user(7, username: "Ana")]
      )

    name = {:errors_test, make_ref()}

    base = [
      name: name,
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    {:ok, _pid} = start_supervised({Telixir, Keyword.merge(base, extra)}, id: name)
    if login?, do: {:ok, _user} = Telixir.login(name, phone: @phone, code: "22222")
    %{client: name, fake: fake}
  end

  defp attempts(fake) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == @method))
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  # A type that comes from a known server error, not from the library.
  defp rpc_type?(type) do
    text = Atom.to_string(type)
    name = String.upcase(text)
    Telixir.Error.from_rpc(400, name).type == type
  end

  defp message(code, text) do
    error = Telixir.Error.from_rpc(code, text)
    Exception.message(error)
  end
end
