defmodule Telixir.Test.Case.Setup do
  # Sets up a Telixir.Test.Case module live (account, cleanup, chat) or on a Telixir.Test.Fake:
  # the
  # count is the two setups, which share their option handling.
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  @moduledoc """
  The setup `Telixir.Test.Case` runs: once per module, the account's client from its saved
  session, and the `:ready` check; before each test, a `Telixir.Test.Chat`, reset. A problem (not logged in, no such chat,
  a missing secret) raises `ArgumentError` saying what to do. With `:fake`, before each test,
  a `Telixir.Test.Fake` and a chat on it instead.
  """

  alias Telixir.Test.Account
  alias Telixir.Test.Case.Ready
  alias Telixir.Test.Chat
  alias Telixir.Test.Cleanup
  alias Telixir.Test.Fake
  alias Telixir.Test.Login.Command
  alias Telixir.Test.SessionLock
  alias Telixir.Test.Transcript.Text

  @doc "Checks the case's `:async` when the module compiles: only a fake runs in parallel."
  @spec async!(boolean(), keyword() | nil | false) :: :ok
  def async!(true, fake) when fake in [nil, false],
    do: fail("live tests run in order: async must be false (it may be true with :fake)")

  def async!(async, _fake) when is_boolean(async), do: :ok

  @doc """
  Once per module (`setup_all`): the account's client, from its saved session, which no other
  run may be using and which must still be logged in on Telegram; then the `:ready` check, once per run. Nothing on a fake.
  """
  @spec start_account(keyword(), keyword() | nil | false) ::
          %{optional(:telixir_client) => {__MODULE__, atom(), reference()}}
  def start_account(opts, fake \\ nil)

  def start_account(_opts, fake) when is_list(fake), do: %{}

  def start_account(opts, _live) do
    account = Keyword.get(opts, :account, :default)
    name = {__MODULE__, account, make_ref()}
    client_opts = ok!(Account.client_opts(account, name), opts)
    :ok = lock(client_opts, opts)
    _pid = ExUnit.Callbacks.start_supervised!({Telixir, client_opts}, id: name)

    unless Telixir.authorized?(name),
      do:
        fail(
          "account #{inspect(account)} isn't logged in; run `#{Command.text(account)}`",
          opts
        )

    :ok = logged_in(name, account, opts)

    case Telixir.get_chat(name, opts[:chat]) do
      {:ok, _chat} ->
        :ok = ready(name, opts)
        %{telixir_client: name}

      {:error, error} ->
        fail("can't find #{inspect(opts[:chat])}: #{Exception.message(error)}", opts)
    end
  end

  # Until the end of the run, not of the module: another run may not start between two modules.
  defp lock(client_opts, opts) do
    {_storage, storage_opts} = Keyword.fetch!(client_opts, :storage)
    path = Keyword.fetch!(storage_opts, :path)

    if ok!(SessionLock.acquire(path), opts) == :acquired,
      do: ExUnit.after_suite(fn _result -> SessionLock.release(path) end)

    :ok
  end

  # authorized?/1 only knows what the session file says: a session ended from another device is
  # found out by asking Telegram.
  defp logged_in(client, account, opts) do
    case Telixir.me(client, refresh: true) do
      {:ok, _user} ->
        :ok

      {:error, error} ->
        account
        |> login_problem(error, Telixir.Error.logged_out?(error))
        |> fail(opts)
    end
  end

  defp login_problem(account, error, true) do
    "Telegram ended the session of account #{inspect(account)} (#{error.message}): logged out " <>
      "from another device, say. Log in again with `#{Command.text(account)}`"
  end

  # A key Telegram forgot gets no answer either: the client can't tell it from a forged error.
  defp login_problem(account, %Telixir.Error{type: :timeout}, false) do
    "Telegram didn't answer account #{inspect(account)}: check the connection. If it works, " <>
      "the session may have ended: delete its file and log in again with " <>
      "`#{Command.text(account)}`"
  end

  defp login_problem(account, error, false),
    do: "can't check account #{inspect(account)} on Telegram: #{Exception.message(error)}"

  defp ready(client, opts) do
    case Ready.check(opts, fn -> open(client, opts) end) do
      :ok -> :ok
      {:error, %Telixir.Error{} = error} -> fail(Exception.message(error), opts)
      # Several lines, redacted and escaped by the chat.
      {:error, message} -> fail("#{inspect(opts[:chat])} isn't ready: #{message}")
    end
  end

  defp open(client, opts) do
    timing = Keyword.take(opts, [:pace, :timeout, :request_timeout, :redact])
    Chat.open(client, opts[:chat], [account: Keyword.get(opts, :account, :default)] ++ timing)
  end

  @doc """
  Before each test, in the test's process: the chat, reset. On a fake: a new
  `Telixir.Test.Fake`, whose account is the bot `opts[:chat]` names, and a chat on it.
  """
  @spec open_chat(map(), keyword(), keyword() | nil | false) ::
          %{required(:chat) => Chat.t(), optional(:fake) => Fake.t()}
  def open_chat(context, opts, fake \\ nil)

  def open_chat(_context, opts, fake) when is_list(fake) do
    {user, fake_opts} = Keyword.pop(fake, :as, "@tester")
    given = Keyword.get(fake_opts, :me, [])
    own = fake_me(opts[:chat])
    me = Keyword.merge(own, given)
    users = Enum.uniq([user | Keyword.get(fake_opts, :users, [])])
    with_users = Keyword.merge(fake_opts, me: me, users: users)
    fake = Fake.start(with_users)
    chat_opts = [label: opts[:chat]] ++ Keyword.take(opts, [:timeout, :request_timeout, :redact])
    {:ok, chat} = Chat.open_fake(fake, user, chat_opts)
    ExUnit.Callbacks.on_exit(fn -> Chat.close(chat) end)
    %{chat: chat, fake: fake}
  end

  def open_chat(%{telixir_client: client}, opts, _live) do
    opened = open(client, opts)
    chat = ok!(opened, opts)
    cleanup? = opts[:cleanup] == true
    ExUnit.Callbacks.on_exit(fn -> finish(chat, cleanup?) end)
    if opts[:reset], do: :ok = Chat.reset(chat, opts[:reset])
    %{chat: chat}
  end

  defp fake_me("@" <> username), do: [username: username, first_name: username, bot?: true]
  defp fake_me(_chat), do: []

  defp finish(chat, true) do
    :ok = Cleanup.run(chat)
    Chat.close(chat)
  end

  defp finish(chat, false), do: Chat.close(chat)

  defp ok!({:ok, value}, _opts), do: value
  defp ok!({:error, %Telixir.Error{} = error}, opts), do: fail(Exception.message(error), opts)
  defp ok!({:error, message}, opts), do: fail(message, opts)

  @spec fail(String.t(), keyword()) :: no_return()
  defp fail(message, opts) do
    safe = Text.diagnostic(message, opts[:redact])
    fail(safe)
  end

  @spec fail(String.t()) :: no_return()
  defp fail(message), do: raise(ArgumentError, "Telixir.Test.Case: " <> message)
end
