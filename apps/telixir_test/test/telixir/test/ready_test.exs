defmodule Telixir.Test.ReadyTest do
  # The account's fake takes one client at a time, and the results are shared by the run.
  use ExUnit.Case, async: false

  alias Telixir.Test.Account
  alias Telixir.Test.Case.Setup
  alias Telixir.Test.Suite

  @case [chat: "@listings_bot", account: :agent, pace: 0, timeout: 2_000]

  test "a bot that answers is asked once per run, and what else it said is read" do
    before = sent()
    opts = [ready: {"/create", ~r/Choose/, timeout: 5_000}] ++ @case
    assert %{telixir_client: client} = Setup.start_account(opts)
    assert sent() == before + 1
    :ok = stop_supervised(client)

    assert %{telixir_client: _client} = Setup.start_account(opts)
    assert sent() == before + 1
  end

  test "other messages may come before the answer, and cleanup deletes them all" do
    fake = Suite.get(:agent)
    before = length(FakeTelegram.deleted(fake))
    # The bot answers "/ready" with an echo; what it had missed is still on its way.
    late = Task.async(fn -> answer_late(fake, sent()) end)
    opts = [ready: {"/ready", "All systems go"}, cleanup: true] ++ @case
    assert %{telixir_client: _client} = Setup.start_account(opts)
    Task.await(late)
    deleted = FakeTelegram.deleted(fake)
    assert [%{id: ids}] = Enum.drop(deleted, before)
    assert length(ids) == 3
  end

  test "a bot that doesn't answer fails with the reason, and only the first module waits" do
    opts = [ready: {"silent", ~r/Hello/, timeout: 300}] ++ @case
    error = assert_raise ArgumentError, fn -> Setup.start_account(opts) end
    assert error.message =~ ~s("@listings_bot" isn't ready: no reply matching ~r/Hello/ within)
    assert error.message =~ "→ silent"
    stop_clients()

    before = sent()
    again = assert_raise ArgumentError, fn -> Setup.start_account(opts) end
    assert again.message =~ "isn't ready: (checked earlier in this run) no reply matching"
    assert sent() == before
  end

  test "a wrong :ready is refused" do
    for ready <- ["/help", {:help, "Commands"}, {"/help", "Commands", timeout: 0}] do
      assert_raise ArgumentError, ~r/ready/, fn ->
        Setup.start_account([ready: ready] ++ @case)
      end

      stop_clients()
    end
  end

  describe "the account's session is checked on Telegram" do
    test "one that ended says so, with the command to log in again" do
      # Its own login: an ended session is erased.
      with_login(fn fake ->
        ended = Keyword.put(@case, :account, :ended)
        FakeTelegram.fail(fake.state, :"users.getUsers", [{401, "SESSION_REVOKED"}])
        error = assert_raise ArgumentError, fn -> Setup.start_account(ended) end
        assert error.message =~ "Telegram ended the session of account :ended (SESSION_REVOKED)"
        assert error.message =~ "`mix telixir.login ended`, in the Mix environment of your choice"
      end)
    end

    test "another failure isn't taken for an ended session" do
      fake = Suite.get(:agent)
      FakeTelegram.fail(fake.state, :"users.getUsers", [{400, "PEER_ID_INVALID"}])
      error = assert_raise ArgumentError, fn -> Setup.start_account(@case) end
      assert error.message =~ "can't check account :agent on Telegram"
      assert error.message =~ "PEER_ID_INVALID"
      stop_clients()
      assert %{telixir_client: _client} = Setup.start_account(@case)
    end
  end

  defp sent do
    calls = FakeTelegram.calls(Suite.get(:agent).state)
    Enum.count(calls, &(&1 == :"messages.sendMessage"))
  end

  defp answer_late(fake, before) do
    if sent() > before do
      Process.sleep(200)
      FakeTelegram.incoming(fake, 7, "All systems go")
    else
      Process.sleep(10)
      answer_late(fake, before)
    end
  end

  # What ExUnit does between modules.
  defp stop_clients do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()

    for {id, _pid, _type, _modules} <- Supervisor.which_children(supervisor),
        do: :ok = stop_supervised(id)
  end

  defp with_login(fun) do
    phone = Suite.get(:fresh_phone)
    fake = FakeTelegram.start(accounts: %{phone => %{id: 43, password: nil}})
    accounts = Account.all()
    agent = Keyword.fetch!(accounts, :agent)
    client = Keyword.put(agent[:client], :dc, {2, {127, 0, 0, 1}, fake.port})
    dir = Suite.get(:dir)
    path = Path.join(dir, "ended.session")
    config = Keyword.merge(agent, session: path, client: client)
    Application.put_env(:telixir_test, :accounts, [{:ended, config} | accounts])
    on_exit(fn -> Application.put_env(:telixir_test, :accounts, accounts) end)
    {:ok, opts} = Account.client_opts(:ended, :ended_login)
    {:ok, pid} = Telixir.start_link(opts)
    {:ok, _user} = Telixir.login(:ended_login, phone: phone, code: "22222")
    :ok = Supervisor.stop(pid)
    fun.(fake)
  end
end
