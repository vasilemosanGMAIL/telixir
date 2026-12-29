defmodule Mix.Tasks.Telixir.Login do
  @shortdoc "Logs a Telixir.Test account in once and saves its encrypted session"

  @moduledoc """
  Logs a test account in and saves its encrypted session, so `Telixir.Test.Case` suites can run
  without logging in:

      mix telixir.login agent            # by QR code (needs the optional :eqrcode)
      mix telixir.login agent --phone    # by phone number and code

  Run it in the Mix environment of your choice (`MIX_ENV`: dev, test, uat...), as long as that one
  has the package and the account's config. To not set `MIX_ENV` every time, name it once in
  your project's `mix.exs`; a `MIX_ENV` that's set still wins:

      def cli, do: [preferred_envs: ["telixir.login": :test]]

  The account is one of `config :telixir_test, accounts: [...]` (`default` when none is named).
  `TG_API_ID`, `TG_API_HASH` and `TG_SESSION_KEY` must be set (see `Telixir.Test.Account`). Run it
  again when Telegram ends the session (logged out from another device, say); an account
  that's still logged in is left as it is.
  """

  use Mix.Task

  alias Telixir.Test.Account
  alias Telixir.Test.Login

  @impl Mix.Task
  def run(args) do
    {opts, names} = OptionParser.parse!(args, strict: [phone: :boolean])
    Mix.Task.run("app.config")
    {:ok, _apps} = Application.ensure_all_started(:telixir_test)
    account = account(names)
    method = if opts[:phone], do: :phone, else: :qr

    case Login.run(account, method: method) do
      {:ok, user_id} -> Mix.shell().info("Logged in: account #{account} is user #{user_id}.")
      {:error, message} -> Mix.raise(message)
    end
  end

  # By the names in the config, so no atom is made from what was typed.
  defp account([]), do: :default

  defp account([name | _rest]) do
    configured = Keyword.keys(Account.all())

    case Enum.find(configured, &(Atom.to_string(&1) == name)) do
      nil ->
        Mix.raise(
          "no Telixir.Test account #{inspect(name)}; configured in this Mix environment: " <>
            inspect(configured)
        )

      account ->
        account
    end
  end
end
