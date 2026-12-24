defmodule Telixir.LoginTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Telixir.Auth
  alias Telixir.Auth.CodeSent
  alias Telixir.Client.Client
  alias Telixir.Client.Config
  alias Telixir.Client.Lookup
  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.FakeServer
  alias Telixir.Storage.Memory
  alias Telixir.TL.Defaults

  doctest Telixir.Auth.QrCode
  doctest Telixir.Client.Config

  @phone "+99966 2 1234"
  @code "22222"

  describe "login/2 with callbacks" do
    test "logs in with a code and remembers the user" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      assert {:ok, %Telixir.User{id: 42, first_name: "Test"}} =
               Telixir.login(client, phone: @phone, code: fn %CodeSent{type: :app} -> @code end)

      assert Telixir.authorized?(client)
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(client)
      # Already logged in: no new code is sent.
      assert {:ok, %Telixir.User{id: 42}} =
               Telixir.login(client, phone: @phone, code: fn -> flunk("no code needed") end)
    end

    test "signs up a new number" do
      %{client: client} = setup_client()

      assert {:ok, %Telixir.User{first_name: "Ana"}} =
               Telixir.login(client, phone: @phone, code: fn -> @code end, first_name: "Ana")
    end

    test "asks for the 2FA password" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})
      password = fn "the usual" -> "secret" end

      assert {:ok, %Telixir.User{id: 42}} =
               Telixir.login(client, phone: @phone, code: @code, password: password)
    end

    test "a wrong 2FA password is an error; a missing one too, and check_password/3 finishes" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      assert {:error, %Telixir.Error{type: :password_hash_invalid}} =
               Telixir.login(client, phone: @phone, code: @code, password: "wrong")

      assert {:password_required, %{hint: "the usual"}} =
               Telixir.login(client, phone: @phone, code: @code)

      # The hint stays out of the exception, which goes to crash logs.
      error =
        assert_raise Telixir.Error, ~r/2FA is on: pass :password/, fn ->
          Telixir.login!(client, phone: @phone, code: @code)
        end

      refute inspect(error) =~ "the usual"

      assert {:ok, %Telixir.User{id: 42}} = Auth.check_password(client, "secret")
    end

    test "a number with no account isn't signed up without :first_name" do
      %{client: client, fake: fake} = setup_client()

      assert {:error, %Telixir.Error{type: :sign_up_required}} =
               Telixir.login(client, phone: @phone, code: @code)

      refute :"auth.signUp" in FakeTelegram.calls(fake.state)
      refute Telixir.authorized?(client)
    end

    test "a client that isn't running is an error, not a crash" do
      assert {:error, %Telixir.Error{type: :not_started}} =
               Auth.send_code(:no_such_client, @phone)
    end
  end

  describe "step by step" do
    test "send_code, sign_in, check_password" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      assert {:ok, %CodeSent{type: :app, length: 5, timeout: 60} = sent} =
               Auth.send_code(client, @phone)

      refute inspect(sent) =~ "99966"

      assert {:error, %Telixir.Error{type: :phone_code_invalid}} =
               Auth.sign_in(client, sent, "11111")

      assert {:password_required, %{hint: "the usual"}} =
               Auth.sign_in(client, sent, @code, timeout: 5_000)

      assert {:ok, %Telixir.User{id: 42}} = Auth.check_password(client, "secret", timeout: 5_000)
    end

    test "each step takes :timeout and refuses other options" do
      %{client: client} = setup_client()
      assert {:ok, sent} = Auth.send_code(client, @phone, timeout: 5_000)

      for step <- [
            fn -> Auth.send_code(client, @phone, limit: 1) end,
            fn -> Auth.sign_in(client, sent, @code, limit: 1) end,
            fn -> Auth.sign_up(client, sent, "Ion", limit: 1) end,
            fn -> Auth.check_password(client, "secret", limit: 1) end,
            fn -> Auth.set_password(client, "new", limit: 1) end,
            fn -> Auth.remove_password(client, "secret", limit: 1) end
          ] do
        assert_raise ArgumentError, step
      end
    end

    test "a paid sign-up or an unexpected answer to send_code is an error" do
      paid = Defaults.object(:"auth.sentCodePaymentRequired")
      other = "+99966 2 5678"
      success = Defaults.object(:"auth.sentCodeSuccess")
      %{client: client} = setup_client(sent_code: %{@phone => paid, other => success})

      assert {:error, %Telixir.Error{type: :payment_required}} = Auth.send_code(client, @phone)

      assert {:error, %Telixir.Error{type: :payment_required}} =
               Telixir.login(client, phone: @phone, code: fn -> flunk("no code was sent") end)

      assert {:error, %Telixir.Error{type: :protocol, message: message}} =
               Auth.send_code(client, other)

      assert message =~ "auth.sentCodeSuccess"
    end

    test "the code length comes from the code type; email set-up has none" do
      six = Defaults.object(:"auth.sentCodeTypeSms", length: 6)
      by_sms = Defaults.object(:"auth.sentCode", type: six, phone_code_hash: "h")
      email_type = Defaults.object(:"auth.sentCodeTypeSetUpEmailRequired")
      email = Defaults.object(:"auth.sentCode", type: email_type, phone_code_hash: "h")

      assert %CodeSent{type: :sms, length: 6} = CodeSent.from_tl(@phone, by_sms)
      assert %CodeSent{type: :set_up_email, length: nil} = CodeSent.from_tl(@phone, email)
    end

    test "sign_up after sign_up_required" do
      %{client: client, fake: fake} = setup_client()
      {:ok, sent} = Auth.send_code(client, @phone)
      assert {:sign_up_required, ^sent} = Auth.sign_in(client, sent, @code)

      assert {:ok, %Telixir.User{first_name: "Ion"}} =
               Auth.sign_up(client, sent, "Ion", last_name: "Popa", timeout: 5_000)

      assert [%{first_name: "Ion", last_name: "Popa"}] =
               for({:"auth.signUp", request} <- FakeTelegram.requests(fake), do: request)
    end
  end

  describe "QR login" do
    test "the scan's updateLoginToken finishes it at once" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      task = qr_task(client, timeout: 10_000)

      assert_receive {:qr, %Auth.QrCode{url: "tg://login?token=" <> _token} = qr}
      refute inspect(qr) =~ "tg://"
      FakeTelegram.accept_login_token(fake, @phone)

      # Tokens live 30 s here, so only the update can finish this quickly.
      assert {:ok, %Telixir.User{id: 42}} = Task.await(task, 2_000)
      assert Telixir.authorized?(client)

      assert {:ok, %Telixir.User{id: 42}} =
               Telixir.qr_login(client, qr: fn _qr -> flunk("no QR") end)
    end

    test "without the update, the export after the token expires finds the scan" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}}, token_expires: 1)

      task = qr_task(client, timeout: 10_000)
      assert_receive {:qr, %Auth.QrCode{}}
      FakeTelegram.accept_login_token(fake, @phone, push: false)
      assert {:ok, %Telixir.User{id: 42}} = Task.await(task, 5_000)
    end

    test "asks for the 2FA password after the scan" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      task = qr_task(client, password: fn "the usual" -> "secret" end)
      assert_receive {:qr, %Auth.QrCode{}}
      FakeTelegram.accept_login_token(fake, @phone)
      assert {:ok, %Telixir.User{id: 42}} = Task.await(task, 5_000)
    end

    test "start_qr_login/2: the codes and the result come to the caller, 2FA with its hint" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      assert {:ok, login} = Auth.start_qr_login(client, timeout: 10_000)
      assert_receive {:telixir_login, ^login, {:qr, %Auth.QrCode{}}}
      FakeTelegram.accept_login_token(fake, @phone)
      assert_receive {:telixir_login, ^login, {:password_required, %{hint: "the usual"}}}, 5_000
      assert {:ok, %Telixir.User{id: 42}} = Auth.check_password(client, "secret")
      assert {:ok, again} = Auth.start_qr_login(client)
      assert_receive {:telixir_login, ^again, {:ok, %Telixir.User{id: 42}}}
    end

    test "cancel_qr_login/1 stops a login; options are checked" do
      %{client: client} = setup_client(token_expires: 30)
      parent = self()
      {:ok, login} = Auth.start_qr_login(client, notify: parent)
      assert_receive {:telixir_login, ^login, {:qr, _code}}
      ref = Process.monitor(login)
      assert Auth.cancel_qr_login(login) == :ok
      assert_receive {:DOWN, ^ref, :process, ^login, :shutdown}
      refute_received {:telixir_login, ^login, _event}

      assert_raise ArgumentError, ~r/unknown options \[:qr\]/, fn ->
        Auth.start_qr_login(client, qr: fn _code -> :ok end)
      end
    end

    test "a new code each time one expires, then :qr_expired" do
      %{client: client} = setup_client(token_expires: 1)
      task = qr_task(client, timeout: 4_000)
      assert_receive {:qr, %Auth.QrCode{url: first}}
      assert_receive {:qr, %Auth.QrCode{url: second}}
      assert first != second
      assert {:error, %Telixir.Error{type: :qr_expired}} = Task.await(task, 15_000)
    end

    test "loginTokenMigrateTo moves the client and imports the token there" do
      home = FakeTelegram.start(dc: 4, accounts: %{@phone => %{id: 42, password: nil}})
      first = FakeTelegram.start(other_dcs: [{4, home.port}], qr_migrate: 4)
      client = start_client(client_opts(first, []))

      task = qr_task(client, timeout: 10_000)
      assert_receive {:qr, %Auth.QrCode{}}
      FakeTelegram.accept_login_token(home, @phone, push: false)
      FakeTelegram.accept_login_token(first, @phone)
      assert {:ok, %Telixir.User{id: 42}} = Task.await(task, 5_000)
      assert :"auth.importLoginToken" in FakeTelegram.calls(home.state)
    end

    test "qr_login!/2 raises for a 2FA account and when the codes expire" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      test = self()

      task =
        Task.async(fn ->
          try do
            Telixir.qr_login!(client, qr: &send(test, {:qr, &1}), timeout: 10_000)
          rescue
            error in Telixir.Error -> error
          end
        end)

      assert_receive {:qr, %Auth.QrCode{}}
      FakeTelegram.accept_login_token(fake, @phone)
      assert %Telixir.Error{type: :password_required} = error = Task.await(task, 5_000)
      refute inspect(error) =~ "the usual"

      %{client: expiring} = setup_client(token_expires: 1)

      assert_raise Telixir.Error, fn ->
        Telixir.qr_login!(expiring, qr: fn _code -> :ok end, timeout: 1_500)
      end
    end

    test "start_qr_login/2 sends its events to the :notify process" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      test = self()
      relay = spawn_link(fn -> relay(test) end)
      {:ok, login} = Auth.start_qr_login(client, notify: relay, timeout: 10_000)

      assert_receive {:relayed, {:telixir_login, ^login, {:qr, %Auth.QrCode{}}}}
      FakeTelegram.accept_login_token(fake, @phone)
      assert_receive {:relayed, {:telixir_login, ^login, {:ok, %Telixir.User{id: 42}}}}, 5_000
      refute_received {:telixir_login, ^login, _event}
    end

    test ":qr must be a one-argument function" do
      %{client: client} = setup_client()
      assert_raise ArgumentError, fn -> Telixir.qr_login(client, qr: fn -> :ok end) end
      assert_raise ArgumentError, ~r/needs :qr/, fn -> Telixir.qr_login(client, []) end

      assert_raise ArgumentError, ~r/unknown options \[:qr_code\]/, fn ->
        Telixir.qr_login(client, qr_code: fn _code -> :ok end)
      end
    end
  end

  describe "bot login" do
    # A made-up token, in @BotFather's shape.
    @token "123456:AAE-fake_bot_token"

    test "logs in as the bot, and again only answers who it is" do
      %{client: client} =
        setup_client(bot_tokens: %{@token => %{id: 123_456, username: "shop_bot"}})

      assert {:ok, %Telixir.User{id: 123_456, bot?: true, username: "shop_bot", phone: nil}} =
               Telixir.login(client, bot_token: @token)

      assert Telixir.authorized?(client)
      assert {:ok, %Telixir.User{id: 123_456}} = Telixir.login(client, bot_token: @token)
    end

    test "a wrong token is an error" do
      %{client: client} = setup_client()

      assert {:error, %Telixir.Error{type: :access_token_invalid}} =
               Telixir.login(client, bot_token: "1:wrong")

      refute Telixir.authorized?(client)
    end

    test "USER_MIGRATE moves the bot to its DC" do
      bot = %{@token => %{id: 123_456, username: "shop_bot"}}
      home = FakeTelegram.start(dc: 4, bot_tokens: bot)
      first = FakeTelegram.start(other_dcs: [{4, home.port}], migrate: %{@token => 4})
      client = start_client(client_opts(first, []))

      assert {:ok, %Telixir.User{id: 123_456, bot?: true}} =
               Telixir.login(client, bot_token: @token)

      assert :"auth.importBotAuthorization" in FakeTelegram.calls(home.state)
    end

    test "with :bot_token the client logs in by itself, retrying server errors" do
      bots = %{@token => %{id: 123_456, username: "shop_bot"}}
      fake = FakeTelegram.start(bot_tokens: bots)
      server_error = {500, "INTERNAL"}

      FakeTelegram.fail(
        fake.state,
        :"auth.importBotAuthorization",
        List.duplicate(server_error, 3)
      )

      log =
        capture_log(fn ->
          client = start_client(client_opts(fake, bot_token: @token, server_error_backoff: 5))
          assert await_authorized(client)
          assert {:ok, %Telixir.User{id: 123_456, bot?: true}} = Telixir.me(client)
        end)

      assert log =~ "bot login failed (:rpc_error); retrying in"
      refute log =~ @token
    end

    test "with a wrong :bot_token the error is logged once and the client stays logged out" do
      fake = FakeTelegram.start([])

      log =
        capture_log(fn ->
          client = start_client(client_opts(fake, bot_token: "1:wrong", server_error_backoff: 5))
          :ok = until_called(fake, :"auth.importBotAuthorization")
          # Time to log it, and to try again if it wrongly did.
          Process.sleep(300)
          refute Telixir.authorized?(client)
        end)

      assert log =~ "bot login failed (:access_token_invalid); not retried"
      refute log =~ "1:wrong"
      assert [_one] = for(:"auth.importBotAuthorization" <- FakeTelegram.calls(fake.state), do: 1)
    end

    test "a session of another account is a mismatch, not that account" do
      bots = %{@token => %{id: 123_456, username: "shop_bot"}}

      %{client: client} =
        setup_client(bot_tokens: bots, accounts: %{@phone => %{id: 42, password: nil}})

      {:ok, %Telixir.User{id: 42}} = Telixir.login(client, phone: @phone, code: fn -> @code end)

      assert {:error, %Telixir.Error{type: :account_mismatch}} =
               Telixir.login(client, bot_token: @token)

      assert {:ok, %Telixir.User{id: 42}} =
               Telixir.login(client, phone: "99966-2-1234", code: & &1)

      assert {:error, %Telixir.Error{type: :account_mismatch}} =
               Telixir.login(client, phone: "+1 555 0100", code: & &1)

      other_bot = %{@token => %{id: 123_456, username: "shop_bot"}}
      %{client: bot} = setup_client(bot_tokens: other_bot)
      {:ok, %Telixir.User{bot?: true}} = Telixir.login(bot, bot_token: @token)

      assert {:error, %Telixir.Error{type: :account_mismatch}} =
               Telixir.login(bot, bot_token: "999:another")

      assert {:error, %Telixir.Error{type: :account_mismatch}} =
               Telixir.login(bot, phone: @phone, code: & &1)
    end

    test ":bot_token is checked when the client starts and hidden from inspect" do
      base = [name: :x, api_id: 1, api_hash: "h"]

      assert_raise ArgumentError, ~r/invalid :bot_token/, fn ->
        Config.new!([{:bot_token, "nope"} | base])
      end

      config = Config.new!([{:bot_token, @token} | base])
      refute inspect(config) =~ @token
    end

    test "bad options raise, never showing the token" do
      %{client: client} = setup_client()

      for {opts, message} <- [
            {[bot_token: "no-colon-secret"], ~r/invalid :bot_token/},
            {[bot_token: "abc:secret"], ~r/invalid :bot_token/},
            {[bot_token: :token], ~r/invalid :bot_token/},
            {[phone: @phone, bot_token: @token], ~r/not both/},
            {[], ~r/:phone .* or :bot_token/},
            {[bot_token: @token, typo: 1], ~r/unknown options \[:typo\]/}
          ] do
        error = assert_raise ArgumentError, message, fn -> Telixir.login(client, opts) end

        for given <- [@token, "no-colon-secret", "abc:secret"],
            do: refute(error.message =~ given)
      end
    end
  end

  describe "2FA settings" do
    test "set, change and remove the password" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)

      assert Auth.set_password(client, "first", hint: "h") == :ok
      assert FakeTelegram.password(fake.state, @phone) == :set

      assert {:error, %Telixir.Error{type: :password_required}} =
               Auth.set_password(client, "second")

      assert {:error, %Telixir.Error{type: :password_hash_invalid}} =
               Auth.set_password(client, "second", current: "nope")

      assert Auth.set_password(client, "second", current: "first", timeout: 5_000) == :ok
      assert Auth.remove_password(client, "second", timeout: 5_000) == :ok
      assert FakeTelegram.password(fake.state, @phone) == nil

      # Each new password's salt ends in 32 random bytes of the client's own.
      salts =
        for {:"account.updatePasswordSettings", %{new_settings: %{new_algo: %{salt1: salt1}}}} <-
              FakeTelegram.requests(fake),
            do: binary_part(salt1, byte_size(salt1), -32)

      assert length(salts) >= 2
      assert Enum.uniq(salts) == salts
    end

    test "an unknown algorithm or unsafe parameters are errors, and nothing is set" do
      unknown = %{_: :passwordKdfAlgoUnknown}

      unsafe = %{
        _: :passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow,
        salt1: <<1::64>>,
        salt2: <<2::64>>,
        g: 2,
        p: <<DH.known_prime()::2048>>
      }

      for {algo, wanted} <- [
            {unknown, ~r/unsupported 2FA password algorithm/},
            {unsafe, ~r/unsafe/}
          ] do
        accounts = %{@phone => %{id: 42, password: nil}}
        %{client: client, fake: fake} = setup_client(accounts: accounts, new_algo: algo)
        {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)

        assert {:error, %Telixir.Error{type: :protocol, message: message}} =
                 Auth.set_password(client, "first")

        assert message =~ wanted
        assert FakeTelegram.password(fake.state, @phone) == nil
      end
    end

    test "an unsafe srp_B from the server is an error before any proof is sent" do
      prime = DH.known_prime()

      for srp_b <- [<<1>>, :binary.encode_unsigned(prime - 1), <<prime::2048>>] do
        %{client: client, fake: fake} =
          setup_client(accounts: %{@phone => %{id: 42, password: "secret"}}, srp_b: srp_b)

        assert {:error, %Telixir.Error{type: :protocol, message: "unsafe 2FA parameters: srp_b"}} =
                 Telixir.login(client, phone: @phone, code: @code, password: "secret")

        refute :"auth.checkPassword" in FakeTelegram.calls(fake.state)
        assert {:error, %Telixir.Error{type: :protocol}} = Auth.remove_password(client, "secret")
      end
    end

    test "a password that isn't a string raises without showing it" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: "secret"}})

      for call <- [
            fn -> Telixir.login(client, phone: @phone, code: @code, password: ~c"secret") end,
            fn ->
              Telixir.login(client, phone: @phone, code: @code, password: fn _h -> :secret end)
            end,
            fn -> Auth.check_password(client, ~c"secret") end,
            fn -> Auth.set_password(client, ~c"secret") end,
            fn -> Auth.set_password(client, "new", current: :secret) end,
            fn -> Auth.remove_password(client, 1234) end
          ] do
        error = assert_raise ArgumentError, call
        refute Exception.message(error) =~ "secret"
        refute Exception.message(error) =~ "1234"
      end
    end
  end

  describe "the session survives a restart" do
    test "a new client with the same storage is logged in without a code" do
      agent = start_supervised!(%{id: :storage, start: {Memory, :start_link, []}})
      fake = FakeTelegram.start(accounts: %{@phone => %{id: 42, password: nil}})
      opts = client_opts(fake, storage: {Telixir.Storage.Memory, agent: agent})

      first = start_client(opts)
      {:ok, _user} = Telixir.login(first, phone: @phone, code: @code)
      :ok = stop_client(first)

      second = start_client(opts)
      assert Telixir.authorized?(second)
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(second)
      calls = FakeTelegram.calls(fake.state)
      assert Enum.count(calls, &(&1 == :"auth.sendCode")) == 1

      %Telixir.Storage.Data{auth_keys: keys, user_id: 42, dc: 2} = Agent.get(agent, & &1.data)
      assert %{2 => %{auth_key: %Telixir.MTProto.AuthKey{}}} = keys
    end
  end

  describe "logging out" do
    test "log_out/2 forgets the user" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: nil}})
      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      assert_raise ArgumentError, fn -> Telixir.log_out(client, limit: 1) end
      assert Telixir.log_out(client, timeout: 5_000) == :ok
      refute Telixir.authorized?(client)
    end

    test "log_out!/1 returns :ok, then raises once logged out" do
      %{client: client} = setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      assert Telixir.log_out!(client) == :ok
      assert_raise Telixir.Error, ~r/AUTH_KEY_UNREGISTERED/, fn -> Telixir.log_out!(client) end
    end

    test "a user other than the logged-in one isn't kept as me" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      assert Client.keep_me(client, %Telixir.User{id: 99}) == :ok
      before = count(fake, :"users.getUsers")
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(client)
      assert count(fake, :"users.getUsers") == before + 1
    end

    test "me/2 is fetched once, again with refresh: true, and forgotten at logout" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}})

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)

      count = fn -> count(fake, :"users.getUsers") end

      before = count.()

      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(client)
      assert %Telixir.User{id: 42} = Telixir.me!(client)
      assert count.() == before + 1
      assert {:ok, %Telixir.User{id: 42}} = Telixir.me(client, refresh: true)
      assert count.() == before + 2

      # Kept beside the entry every request reads, not in it (each read copies the entry).
      {:ok, pid, entry} = Lookup.lookup(client)
      refute Map.has_key?(entry, :me)

      assert [{^pid, %Telixir.User{id: 42}}] =
               Registry.lookup(Telixir.Client.Registry, {:telixir_me, client})

      assert {:ok, %Telixir.User{id: 42}} = Lookup.me(pid)

      assert Telixir.log_out(client) == :ok
      assert Registry.lookup(Telixir.Client.Registry, {:telixir_me, client}) == []

      assert {:error, %Telixir.Error{type: :auth_key_unregistered, code: 401}} =
               Telixir.me(client)
    end

    test "a revoked session is noticed and reported to the owner" do
      %{client: client, fake: fake} =
        setup_client(accounts: %{@phone => %{id: 42, password: nil}}, owner: self())

      {:ok, _user} = Telixir.login(client, phone: @phone, code: @code)
      revoked = {401, "SESSION_REVOKED"}
      FakeTelegram.fail(fake.state, :"users.getUsers", [revoked, revoked])

      assert {:error, %Telixir.Error{type: :session_revoked, code: 401}} = Telixir.me(client)
      assert_receive {:tg, ^client, {:logged_out, :session_revoked}}
      refute Telixir.authorized?(client)

      # Another request failing the same way doesn't report the logout again.
      assert {:error, %Telixir.Error{type: :session_revoked}} = Telixir.me(client)
      refute_receive {:tg, ^client, {:logged_out, _reason}}, 200
    end
  end

  defp relay(test) do
    receive do
      message ->
        send(test, {:relayed, message})
        relay(test)
    end
  end

  # Runs Telixir.qr_login/2 in a task; each QR code is sent to the test as {:qr, code}.
  defp qr_task(client, opts) do
    test = self()
    Task.async(fn -> Telixir.qr_login(client, [qr: &send(test, {:qr, &1})] ++ opts) end)
  end

  defp setup_client(opts \\ []) do
    {owner, fake_opts} = Keyword.pop(opts, :owner)
    fake = FakeTelegram.start(fake_opts)
    client = start_client(client_opts(fake, owner: owner))
    %{client: client, fake: fake}
  end

  defp client_opts(fake, extra) do
    base = [
      name: {:test_client, make_ref()},
      api_id: 1,
      api_hash: "test-hash",
      test: true,
      dc: {2, {127, 0, 0, 1}, fake.port},
      rsa_keys: [FakeServer.rsa().public]
    ]

    Keyword.merge(base, Enum.reject(extra, &match?({_key, nil}, &1)))
  end

  defp await_authorized(client, attempts \\ 300) do
    cond do
      Telixir.authorized?(client) -> true
      attempts == 0 -> false
      true -> await_authorized_later(client, attempts - 1)
    end
  end

  defp await_authorized_later(client, attempts) do
    Process.sleep(10)
    await_authorized(client, attempts)
  end

  defp start_client(opts) do
    {:ok, _pid} = start_supervised({Telixir, opts}, id: opts[:name])
    opts[:name]
  end

  defp stop_client(name), do: stop_supervised(name)

  defp count(fake, method) do
    calls = FakeTelegram.calls(fake.state)
    Enum.count(calls, &(&1 == method))
  end

  defp until_called(fake, method, tries \\ 500) do
    cond do
      method in FakeTelegram.calls(fake.state) -> :ok
      tries == 0 -> flunk("#{method} was never called")
      true -> Process.sleep(10) && until_called(fake, method, tries - 1)
    end
  end
end
