defmodule Telixir.Test.Suite do
  @moduledoc """
  The fake world telixir_test's own tests run against: a fake Telegram per account (a fake DC
  accepts one auth key), a scripted listings bot (user 7, `@listings_bot`), and the
  environment and config a project would have, with session files in a temporary
  directory. `:agent` is logged in through the real session file; `:fresh`, `:scanner` and
  `:wrong` are for the login tests, `:nobody` is never logged in.
  """

  alias Telixir.MTProto.FakeServer
  alias Telixir.Test.Account

  @agent_phone "+99966 2 1234"
  @fresh_phone "+99966 2 5678"
  @twofa_phone "+99966 2 9012"

  @doc "Starts the fakes, sets the environment and config, and logs `:agent` in."
  @spec start() :: :ok
  def start do
    dir = temporary_dir()
    put_secrets()

    # One fake per account: a fake DC accepts one auth key.
    agent = fake(@agent_phone, 42, bots: %{7 => &listings_bot/1})
    fakes = login_fakes()
    accounts = for {name, fake} <- fakes, do: {name, account(dir, "#{name}", fake)}

    Application.put_env(:telixir_test, :accounts, [
      {:agent, account(dir, "agent", agent)} | accounts
    ])

    more = %{agent: agent, fresh_phone: @fresh_phone, twofa_phone: @twofa_phone, dir: dir}
    Application.put_env(:telixir_test, :suite, Map.merge(fakes, more))
    log_in(:agent, @agent_phone)
  end

  defp temporary_dir do
    random = :crypto.strong_rand_bytes(9)
    dir = Path.join(System.tmp_dir!(), "telixir_test_suite_" <> Base.url_encode64(random))
    File.mkdir_p!(dir)
    dir
  end

  # Fake credentials, and a fresh key: what a project sets in its environment.
  defp put_secrets do
    key = :crypto.strong_rand_bytes(32)
    System.put_env("TG_API_ID", "1")
    System.put_env("TG_API_HASH", "test-hash")
    System.put_env("TG_SESSION_KEY", Base.encode64(key))
  end

  defp login_fakes do
    plain = Map.new([:fresh, :scanner, :wrong, :nobody], &{&1, fake(@fresh_phone, 43, [])})

    Map.merge(plain, %{
      twofa: fake(@twofa_phone, 44, [], "test-only-password"),
      newcomer: fake(@fresh_phone, 45, [])
    })
  end

  @doc "A value the suite set up: an account's fake (by its name), `:fresh_phone`, `:dir`."
  @spec get(atom()) :: term()
  def get(key) do
    suite = Application.fetch_env!(:telixir_test, :suite)
    Map.fetch!(suite, key)
  end

  defp fake(phone, id, opts, password \\ nil) do
    directory = [
      FakeTelegram.directory_user(7,
        username: "listings_bot",
        first_name: "Listings",
        bot: true,
        bot_info_version: 1
      )
    ]

    FakeTelegram.start(
      [accounts: %{phone => %{id: id, password: password}}, directory: directory] ++ opts
    )
  end

  defp account(dir, name, fake) do
    [
      session: Path.join(dir, "#{name}.session"),
      test: true,
      client: [
        dc: {2, {127, 0, 0, 1}, fake.port},
        rsa_keys: [FakeServer.rsa().public]
      ]
    ]
  end

  defp log_in(account, phone) do
    name = {:suite_login, account}
    {:ok, opts} = Account.client_opts(account, name)
    {:ok, pid} = Telixir.start_link(opts)
    {:ok, _user} = Telixir.login(name, phone: phone, code: "22222")
    :ok = Supervisor.stop(pid)
  end

  @house %{_: :inlineButtonTypeCallback, data: "type:house"}
  @commercial %{_: :inlineButtonTypeCallback, data: "type:commercial"}

  @doc "What the scripted bot answers (see `FakeTelegram.react/3`)."
  @spec listings_bot(term()) :: [{String.t(), keyword()}]
  def listings_bot({:message, "/create"}),
    do: [{"Choose the type of property", reply_markup: types()}]

  def listings_bot({:message, "/cancel"}), do: [{"Nothing to cancel", []}]
  def listings_bot({:message, "silent"}), do: []
  def listings_bot({:message, text}), do: [{"Echo: " <> text, []}]

  def listings_bot({:callback, "type:" <> type}),
    do: [{"Template for #{type}", []}, {"Fill in the form and send it", []}]

  def listings_bot({:media, _caption}), do: [{"Got 1 file", []}]
  def listings_bot({:album, count}), do: [{"Got #{count} files", []}]

  defp types do
    row = fn buttons -> %{_: :keyboardInlineButtonRow, buttons: buttons} end
    button = fn text, type -> %{_: :keyboardInlineButton, text: text, type: type} end

    %{
      _: :replyInlineMarkup,
      rows: [row.([button.("House", @house), button.("Apartment", @commercial)])]
    }
  end
end
