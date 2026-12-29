defmodule Telixir.Test.Account do
  @moduledoc """
  A test account: the Telegram account a suite drives, named in the project's config and
  logged in once with `mix telixir.login`.

      # config/test.exs
      config :telixir_test, accounts: [agent: [session: "~/.tg_test/agent.session"]]

  Per account:

    * `:session` - where its encrypted session file lives (default
      `~/.tg_test/NAME.session`). Keep it outside the project: `mix telixir.login` refuses a
      path git would commit
    * `:test` - use Telegram's test servers (default `false`: they no longer accept test
      numbers, so suites use real accounts on the production servers)
    * `:client` - more options for the `Telixir` client (see the options in `Telixir`)

  Secrets never go in config files. They come from the environment:

    * `TG_API_ID`, `TG_API_HASH` - your app's credentials, from my.telegram.org under
      "API development tools". The test and production configurations shown there aren't
      needed: the client knows Telegram's servers
    * `TG_SESSION_KEY` - a key you create yourself, once: Telegram doesn't give it. 32
      random bytes in base64 that encrypt the session files on your disk. Keep it: a
      session can only be read with the key it was saved with (if it's lost, log in again).
      In PowerShell, this saves one for your user (open a new terminal afterwards):

          [Environment]::SetEnvironmentVariable("TG_SESSION_KEY",
            [Convert]::ToBase64String(
              [Security.Cryptography.RandomNumberGenerator]::GetBytes(32)), "User")

      Elsewhere, run `openssl rand -base64 32` once and set `TG_SESSION_KEY` to its output
      from your secret store (CI secrets, a password manager)
  """

  alias Telixir.Test.Login.Command

  @from_my_telegram ": your app's api_id and api_hash are on my.telegram.org, under " <>
                      "\"API development tools\" (see Telixir.Test.Account)"

  @new_key """
  TG_SESSION_KEY isn't from Telegram: you create it once and keep it (32 random bytes in \
  base64; it encrypts the session file). In PowerShell, this saves one for your user; open \
  a new terminal afterwards:

      [Environment]::SetEnvironmentVariable("TG_SESSION_KEY", [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)), "User")

  Elsewhere, run `openssl rand -base64 32` once and set TG_SESSION_KEY to its output from \
  your secret store. See Telixir.Test.Account.\
  """

  @doc "The accounts configured (`config :telixir_test, accounts: [...]`), by name."
  @spec all() :: keyword()
  def all, do: Application.get_env(:telixir_test, :accounts, [])

  @doc """
  The options to start the `Telixir` client of `account` under `name`, or an error saying what's
  missing or wrong. The session file, when there is one, must open with `TG_SESSION_KEY`:
  checked here, before a client starts, so a wrong key is an error that says what to do.
  The result holds the API hash and the session key: never print it.
  """
  @spec client_opts(atom(), term()) :: {:ok, keyword()} | {:error, String.t()}
  def client_opts(account, name) do
    with {:ok, config} <- config(account),
         {:ok, api_id, api_hash} <- credentials(),
         {:ok, key} <- key(),
         path = session_path(account, config),
         :ok <- readable(account, path, key) do
      storage = {Telixir.Storage.File, path: path, key: key}
      base = [name: name, api_id: api_id, api_hash: api_hash, test: config[:test] == true]
      {:ok, base ++ [storage: storage] ++ Keyword.get(config, :client, [])}
    end
  end

  @doc "Where `account`'s session file is (expanded)."
  @spec session_path(atom(), keyword()) :: Path.t()
  def session_path(account, config \\ []) do
    path = config[:session] || Path.join("~/.tg_test", "#{account}.session")
    Path.expand(path)
  end

  @doc "The config of `account`, or an error naming the accounts there are."
  @spec config(atom()) :: {:ok, keyword()} | {:error, String.t()}
  def config(account) do
    case Keyword.fetch(all(), account) do
      {:ok, config} ->
        {:ok, config}

      :error ->
        {:error,
         "no Telixir.Test account #{inspect(account)}; configured in this Mix environment: " <>
           inspect(Keyword.keys(all()))}
    end
  end

  defp credentials do
    with {:ok, id} <- app_env("TG_API_ID"),
         {:ok, hash} <- app_env("TG_API_HASH") do
      case Integer.parse(id) do
        {api_id, ""} -> {:ok, api_id, hash}
        _other -> {:error, "TG_API_ID must be your app's numeric api_id"}
      end
    end
  end

  defp app_env(name) do
    case env(name) do
      {:ok, value} -> {:ok, value}
      {:error, message} -> {:error, message <> @from_my_telegram}
    end
  end

  # No file yet is fine: logging in writes it.
  defp readable(account, path, key) do
    {:ok, storage} = Telixir.Storage.File.init(path: path, key: key)

    case Telixir.Storage.File.load(storage) do
      {:ok, _data_or_none} ->
        :ok

      {:error, :decrypt_failed} ->
        {:error,
         "can't read the session file #{path}: it was saved with another TG_SESSION_KEY, " <>
           "or it's damaged. Set the key it was saved with, or delete the file and log in " <>
           "again with #{Command.text(account)}"}

      {:error, :invalid_data} ->
        {:error,
         "can't read the session file #{path}: it's from another version of the library. " <>
           "Delete it and log in again with #{Command.text(account)}"}

      {:error, reason} ->
        {:error, "can't read the session file #{path} (#{inspect(reason)})"}
    end
  end

  defp key do
    case env("TG_SESSION_KEY") do
      {:ok, encoded} -> decode_key(String.trim(encoded))
      {:error, message} -> {:error, message <> ". " <> @new_key}
    end
  end

  defp decode_key(encoded) do
    case Base.decode64(encoded) do
      {:ok, <<key::binary-size(32)>>} -> {:ok, key}
      _other -> {:error, "TG_SESSION_KEY must be 32 random bytes, base64-encoded. " <> @new_key}
    end
  end

  defp env(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _missing -> {:error, "set #{name} first"}
    end
  end
end
