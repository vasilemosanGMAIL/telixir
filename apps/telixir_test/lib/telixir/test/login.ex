defmodule Telixir.Test.Login do
  @moduledoc """
  Logs a `Telixir.Test.Account` in once and leaves its encrypted session file behind, for
  `mix telixir.login`. It talks through a Mix shell (`Mix.shell/0`), so it can be driven from
  tests; the prompts are `Telixir.Test.Login.Flow`.

  By QR code (default; needs EQRCode, see `Telixir.Test.QR`): scan it in Telegram on your phone,
  under Settings → Devices → Link Desktop Device. Or by phone (`method: :phone`): the number,
  the code Telegram sends, and the 2FA password when the account has one. Nothing typed is
  stored or printed; the session file is encrypted with `TG_SESSION_KEY`. An account that's
  still logged in is left as it is. A session revoked or expired on Telegram prompts
  for a new login; other request failures are reported without discarding the session.

  It refuses a session a live run is using (`Telixir.Test.Case`), and a session path that git would commit (inside a work tree and not ignored).
  """

  alias Telixir.Test.Account
  alias Telixir.Test.Login.Flow
  alias Telixir.Test.Login.PathCheck
  alias Telixir.Test.SessionLock

  @expired_sessions [
    :auth_key_unregistered,
    :auth_key_invalid,
    :session_revoked,
    :session_expired
  ]

  @doc """
  Logs `account` in. Options: `:method` (`:qr` or `:phone`), `:shell` (default
  `Mix.shell/0`). Returns the account's user id, or an error to show.
  """
  @spec run(atom(), keyword()) :: {:ok, integer()} | {:error, String.t()}
  def run(account, opts \\ []) do
    shell = opts[:shell] || Mix.shell()
    method = opts[:method] || :qr
    name = {__MODULE__, account, make_ref()}

    with {:ok, config} <- Account.config(account),
         path = Account.session_path(account, config),
         :ok <- PathCheck.check(path),
         :ok <- Flow.check(method),
         {:ok, client_opts} <- Account.client_opts(account, name),
         {:ok, lock} <- SessionLock.acquire(path) do
      try do
        run(client_opts, name, method, shell)
      after
        if lock == :acquired, do: SessionLock.release(path)
      end
    end
  end

  defp run(client_opts, name, method, shell) do
    with {:ok, pid} <- start(client_opts) do
      try do
        log_in(name, method, shell)
      after
        Supervisor.stop(pid)
      end
    end
  end

  # The options hold secrets: a failure is reported without them.
  defp start(client_opts) do
    case Telixir.start_link(client_opts) do
      {:ok, pid} -> {:ok, pid}
      _ignore_or_error -> {:error, "the Telegram client didn't start"}
    end
  end

  defp log_in(client, method, shell) do
    result =
      if Telixir.authorized?(client),
        do: current(client, method, shell),
        else: authenticate(client, method, shell)

    logged_in(result)
  end

  defp current(client, method, shell) do
    case Telixir.me(client) do
      {:error, %Telixir.Error{type: type}}
      when type in @expired_sessions ->
        authenticate(client, method, shell)

      result ->
        result
    end
  end

  defp authenticate(client, :qr, shell), do: Flow.qr(client, shell)
  defp authenticate(client, :phone, shell), do: Flow.phone(client, shell)

  defp logged_in({:ok, user}), do: {:ok, user.id}

  defp logged_in({:error, %Telixir.Error{} = error}),
    do: {:error, "login failed: " <> Exception.message(error)}

  defp logged_in({:error, message}), do: {:error, message}
end
