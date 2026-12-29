defmodule Telixir.Test.LoginTest do
  # The environment and Mix's shell are global.
  use ExUnit.Case, async: false

  alias Telixir.MTProto.FakeServer
  alias Telixir.Test.Account
  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Login
  alias Telixir.Test.Login.Command
  alias Telixir.Test.QR
  alias Telixir.Test.SessionLock
  alias Telixir.Test.Suite

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
  end

  describe "accounts" do
    test "client options from config and environment; what's missing is named" do
      assert {:ok, opts} = Account.client_opts(:agent, :name)
      assert opts[:api_id] == 1 and opts[:test] == true
      assert {Telixir.Storage.File, [path: path, key: <<_key::binary-size(32)>>]} = opts[:storage]
      assert path == Account.session_path(:agent, Keyword.fetch!(Account.all(), :agent))
      assert Account.session_path(:other) == Path.expand("~/.tg_test/other.session")

      with_env("TG_API_ID", "abc", fn ->
        assert {:error, "TG_API_ID must be your app's numeric api_id"} =
                 Account.client_opts(:agent, :n)
      end)

      with_env("TG_API_HASH", nil, fn ->
        assert {:error, "set TG_API_HASH first: your app's api_id and api_hash are on " <> rest} =
                 Account.client_opts(:agent, :n)

        assert rest =~ "my.telegram.org"
      end)
    end

    test "a missing or bad session key says how to create one" do
      # A copied key often ends with a newline: it's trimmed.
      key = System.get_env("TG_SESSION_KEY")

      with_env("TG_SESSION_KEY", key <> "\n", fn ->
        assert {:ok, _opts} = Account.client_opts(:agent, :n)
      end)

      with_env("TG_SESSION_KEY", "short", fn ->
        assert {:error, "TG_SESSION_KEY must be 32 random bytes, base64-encoded. " <> how} =
                 Account.client_opts(:agent, :n)

        assert how =~ "isn't from Telegram"
        assert how =~ "RandomNumberGenerator]::GetBytes(32)"
      end)

      with_env("TG_SESSION_KEY", nil, fn ->
        assert {:error, "set TG_SESSION_KEY first. TG_SESSION_KEY isn't from Telegram" <> how} =
                 Account.client_opts(:agent, :n)

        assert how =~ "openssl rand -base64 32"
      end)
    end
  end

  describe "a session file saved with another key" do
    setup do
      dir = Suite.get(:dir)
      path = Path.expand("garbled.session", dir)
      File.write!(path, :crypto.strong_rand_bytes(100))
      accounts = Account.all()
      nobody = Keyword.fetch!(accounts, :nobody)
      config = Keyword.put(nobody, :session, path)
      Application.put_env(:telixir_test, :accounts, Keyword.put(accounts, :garbled, config))
      on_exit(fn -> Application.put_env(:telixir_test, :accounts, accounts) end)
      %{path: path}
    end

    test "logging in says what to do, and leaves the file", %{path: path} do
      assert {:error, message} = Login.run(:garbled, method: :phone)

      assert message ==
               "can't read the session file #{path}: it was saved with another " <>
                 "TG_SESSION_KEY, or it's damaged. Set the key it was saved with, or delete " <>
                 "the file and log in again with " <> Command.text(:garbled)

      assert File.exists?(path)
    end

    test "a suite's setup says the same", %{path: path} do
      error =
        assert_raise ArgumentError, fn ->
          Setup.start_account(chat: "@listings_bot", account: :garbled)
        end

      assert error.message =~ "can't read the session file #{path}"
    end

    test "one that opens with the key but can't be decoded says to log in again", %{path: path} do
      # Encrypted with the suite's key, holding an atom no module has (written by hand).
      encoded = System.get_env("TG_SESSION_KEY")
      key = Base.decode64!(encoded)
      random = :crypto.strong_rand_bytes(8)
      name = "telixir_never_seen_" <> Base.encode16(random)
      plain = <<131, 119, byte_size(name), name::binary>>
      iv = :crypto.strong_rand_bytes(12)
      aad = "tg-storage-v1"
      {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plain, aad, true)
      File.write!(path, ["TGS1", iv, tag, cipher])

      assert {:error, message} = Login.run(:garbled, method: :phone)
      assert message =~ "it's from another version of the library. Delete it and log in again"
    end
  end

  describe "logging in" do
    test "by phone, with the code typed at the prompt" do
      send(self(), {:mix_shell_input, :prompt, Suite.get(:fresh_phone)})
      send(self(), {:mix_shell_input, :prompt, "22222"})
      assert {:ok, 43} = Login.run(:fresh, method: :phone, shell: Mix.Shell.Process)
      assert_received {:mix_shell, :prompt, ["Phone number" <> _rest]}

      # Logged in now: the session file holds it, and running again changes nothing.
      assert {:ok, 43} = Login.run(:fresh, method: :phone)
    end

    test "by QR code, scanned on another device" do
      scanner = Suite.get(:scanner)

      # The QR callback runs in the login's own process: its output isn't checked here
      # (Telixir.Test.QR is, below).
      task = Task.async(fn -> Login.run(:scanner, shell: Mix.Shell.Quiet) end)

      :ok = await_token(scanner)
      :ok = FakeTelegram.accept_login_token(scanner, Suite.get(:fresh_phone))
      assert {:ok, 43} = Task.await(task, 10_000)
    end

    test "with a 2FA password, typed at its prompt" do
      send(self(), {:mix_shell_input, :prompt, Suite.get(:twofa_phone)})
      send(self(), {:mix_shell_input, :prompt, "22222"})
      send(self(), {:mix_shell_input, :prompt, "test-only-password"})
      assert {:ok, 44} = Login.run(:twofa, method: :phone)
      assert_received {:mix_shell, :prompt, ["2FA password" <> _hint]}
    end

    test "a number without an account is never signed up" do
      send(self(), {:mix_shell_input, :prompt, "+99966 2 0000"})
      send(self(), {:mix_shell_input, :prompt, "22222"})

      assert {:error, "this number has no Telegram account" <> _rest} =
               Login.run(:newcomer, method: :phone)
    end

    test "a wrong code and an unknown number are errors to show" do
      send(self(), {:mix_shell_input, :prompt, Suite.get(:fresh_phone)})
      send(self(), {:mix_shell_input, :prompt, "00000"})
      assert {:error, "login failed: " <> _reason} = Login.run(:wrong, method: :phone)
      assert {:error, "no Telixir.Test account :missing" <> _rest} = Login.run(:missing)
    end

    test "a session file git would commit is refused" do
      inside = Path.join(File.cwd!(), "telixir_test_not_ignored.data")
      accounts = Account.all()

      Application.put_env(
        :telixir_test,
        :accounts,
        Keyword.put(accounts, :leaky, session: inside)
      )

      on_exit(fn -> Application.put_env(:telixir_test, :accounts, accounts) end)

      assert {:error, message} = Login.run(:leaky, method: :phone)
      assert message =~ "inside a git work tree and not ignored"
      refute File.exists?(inside)
    end
  end

  describe "a saved session rejected by Telegram" do
    setup do
      phone = Suite.get(:fresh_phone)
      fake = FakeTelegram.start(accounts: %{phone => %{id: 43, password: nil}})

      dir = Suite.get(:dir)
      path = Path.join(dir, "revoked-#{System.unique_integer([:positive])}.session")

      accounts = Account.all()

      config = [
        session: path,
        test: true,
        client: [
          dc: {2, {127, 0, 0, 1}, fake.port},
          rsa_keys: [FakeServer.rsa().public]
        ]
      ]

      Application.put_env(:telixir_test, :accounts, Keyword.put(accounts, :revoked, config))
      on_exit(fn -> Application.put_env(:telixir_test, :accounts, accounts) end)
      send(self(), {:mix_shell_input, :prompt, phone})
      send(self(), {:mix_shell_input, :prompt, "22222"})
      assert {:ok, 43} = Login.run(:revoked, method: :phone)
      %{fake: fake, phone: phone}
    end

    for error <- [
          "AUTH_KEY_UNREGISTERED",
          "AUTH_KEY_INVALID",
          "SESSION_REVOKED",
          "SESSION_EXPIRED"
        ] do
      test "#{error} prompts for a new phone login and saves the replacement", %{
        fake: fake,
        phone: phone
      } do
        :ok = FakeTelegram.forget_login(fake)
        FakeTelegram.fail(fake.state, :"users.getUsers", [{401, unquote(error)}])
        send(self(), {:mix_shell_input, :prompt, phone})
        send(self(), {:mix_shell_input, :prompt, "22222"})

        assert {:ok, 43} = Login.run(:revoked, method: :phone)
        assert {:ok, 43} = Login.run(:revoked, method: :phone)
        calls = FakeTelegram.calls(fake.state)
        assert Enum.count(calls, &(&1 == :"auth.sendCode")) == 2
      end
    end

    test "a revoked session can log in again by QR", %{fake: fake, phone: phone} do
      :ok = FakeTelegram.forget_login(fake)
      task = Task.async(fn -> Login.run(:revoked, shell: Mix.Shell.Quiet) end)
      :ok = await_token(fake)
      :ok = FakeTelegram.accept_login_token(fake, phone)
      assert {:ok, 43} = Task.await(task, 10_000)
      assert {:ok, 43} = Login.run(:revoked)
    end

    test "an unrelated failure is a readable Mix error without new login prompts", %{fake: fake} do
      before = FakeTelegram.calls(fake.state)
      FakeTelegram.fail(fake.state, :"users.getUsers", [{400, "PEER_ID_INVALID"}])

      assert_raise Mix.Error, ~r/login failed:.*PEER_ID_INVALID/, fn ->
        Mix.Tasks.Telixir.Login.run(["revoked", "--phone"])
      end

      after_failure = FakeTelegram.calls(fake.state)

      assert Enum.count(before, &(&1 == :"auth.sendCode")) ==
               Enum.count(after_failure, &(&1 == :"auth.sendCode"))

      assert {:ok, 43} = Login.run(:revoked, method: :phone)
    end
  end

  describe "a session another run is using" do
    setup do
      accounts = Account.all()
      nobody = Keyword.fetch!(accounts, :nobody)
      dir = Suite.get(:dir)
      path = Path.expand("busy.session", dir)
      config = Keyword.put(nobody, :session, path)
      Application.put_env(:telixir_test, :accounts, Keyword.put(accounts, :busy, config))
      on_exit(fn -> Application.put_env(:telixir_test, :accounts, accounts) end)

      # The lock of another BEAM instance.
      other = start_supervised!({SessionLock, []})
      {:ok, :acquired} = SessionLock.acquire(path, other)
      %{path: path, other: other}
    end

    test "stops a suite before its client starts, and a login", %{path: path, other: other} do
      error =
        assert_raise ArgumentError, fn ->
          Setup.start_account(chat: "@listings_bot", account: :busy)
        end

      assert error.message =~ "another run is using the session #{path} (process "
      assert {:ok, supervisor} = ExUnit.fetch_test_supervisor()
      assert [{SessionLock, ^other, _type, _modules}] = Supervisor.which_children(supervisor)

      assert {:error, message} = Login.run(:busy, method: :phone)
      assert message =~ "another run is using the session #{path}"
    end

    test "a suite keeps the session for the whole run; a login gives it back", context do
      %{path: path, other: other} = context
      :ok = SessionLock.release(path, other)
      refused_login()
      assert {:ok, :acquired} = SessionLock.acquire(path, other)
      :ok = SessionLock.release(path, other)

      assert_raise ArgumentError, ~r/isn't logged in/, fn ->
        Setup.start_account(chat: "@listings_bot", account: :busy)
      end

      assert {:error, _busy} = SessionLock.acquire(path, other)

      # A login in the run that has it doesn't give it away.
      refused_login()
      assert {:error, _busy} = SessionLock.acquire(path, other)
      :ok = SessionLock.release(path)
    end
  end

  # A login that ends without one.
  defp refused_login do
    fake = Suite.get(:nobody)
    FakeTelegram.fail(fake.state, :"auth.sendCode", [{400, "PHONE_NUMBER_INVALID"}])
    send(self(), {:mix_shell_input, :prompt, "+0"})
    assert {:error, "login failed: " <> _reason} = Login.run(:busy, method: :phone)
  end

  describe "Telixir.Test.Case setup" do
    # Not in Telixir.Test.CaseTest: there the module's own client of :agent is running, and the
    # fake
    # serves one session per key.
    test "an account that isn't logged in, or a chat that isn't there" do
      assert_raise ArgumentError, ~r/run `mix telixir.login nobody`, in the Mix/, fn ->
        Setup.start_account(chat: "@listings_bot", account: :nobody)
      end

      assert_raise ArgumentError, ~r/can't find "@nobody_here"/, fn ->
        Setup.start_account(chat: "@nobody_here", account: :agent)
      end

      assert_raise ArgumentError, ~r/no Telixir.Test account :missing/, fn ->
        Setup.start_account(chat: "@listings_bot", account: :missing)
      end
    end
  end

  describe "mix telixir.login" do
    test "an account still logged in is left as it is; unknown names are refused" do
      Mix.Tasks.Telixir.Login.run(["agent", "--phone"])
      assert_received {:mix_shell, :info, ["Logged in: account agent is user 42."]}

      assert_raise Mix.Error, ~r/no Telixir.Test account "nope"/, fn ->
        Mix.Tasks.Telixir.Login.run(["nope"])
      end

      assert_raise Mix.Error, ~r/no Telixir.Test account :default/, fn ->
        Mix.Tasks.Telixir.Login.run([])
      end
    end
  end

  test "QR codes are drawn" do
    assert QR.available?()
    lines = QR.lines("tg://login?token=AAAA")
    assert length(lines) > 10 and Enum.all?(lines, &String.ends_with?(&1, "\e[0m"))

    # Palette whites (foreground 97 and background 107) can differ in terminal themes.
    # The quiet zone must have identical, absolute white for both halves of each cell.
    white = "\e[38;2;255;255;255;48;2;255;255;255m▀"
    margin = Enum.take(lines, 2) ++ Enum.take(lines, -2)

    for line <- margin do
      assert String.replace(line, [white, "\e[0m"], "") == ""
    end

    for line <- lines do
      assert String.starts_with?(line, String.duplicate(white, 4))
      assert String.ends_with?(line, String.duplicate(white, 4) <> "\e[0m")
    end

    assert Enum.any?(lines, &String.contains?(&1, "\e[38;2;0;0;0;"))
    assert Enum.any?(lines, &String.contains?(&1, ";48;2;0;0;0m"))
  end

  defp await_token(fake, attempts \\ 200) do
    cond do
      :"auth.exportLoginToken" in FakeTelegram.calls(fake.state) -> :ok
      attempts == 0 -> flunk("no login token was asked for")
      true -> Process.sleep(10) && await_token(fake, attempts - 1)
    end
  end

  defp with_env(name, value, fun) do
    old = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    try do
      fun.()
    after
      System.put_env(name, old)
    end
  end
end
