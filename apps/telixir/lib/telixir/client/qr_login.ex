defmodule Telixir.Client.QrLogin do
  @moduledoc """
  The QR login flow behind `Telixir.Auth.qr_login/2` ([spec](https://core.telegram.org/api/qr-login)).

  Export a login token and show it. When it's scanned the server sends `updateLoginToken`
  (`Telixir.Client.Client.watch_login_token/1`), and the next export returns the authorization or
  the DC to import the token on. Without the update, the export after the token expires finds
  the scan too. The 2FA step, when needed, is left to `Telixir.Auth`.
  """

  alias Telixir.Auth.QrCode
  alias Telixir.Client.Client
  alias Telixir.Client.Requests

  @default_timeout 120_000

  @typedoc "How the scan ended."
  @type result ::
          {:ok, Telixir.User.t()}
          | {:password_required, %{hint: String.t()}}
          | {:error, Telixir.Error.t()}

  @doc "Runs the flow for a client that isn't logged in. Options as in `Telixir.Auth.qr_login/2`."
  @spec run(term(), keyword()) :: result()
  def run(client, opts) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, ref} <- Client.watch_login_token(client) do
      ctx = %{client: client, ref: ref, deadline: deadline, show: Keyword.fetch!(opts, :qr)}

      try do
        ctx
        |> export()
        |> step(ctx)
      after
        Client.unwatch_login_token(client, ref)
      end
    end
  end

  defp export(ctx) do
    config = Client.config(ctx.client)

    request = %{
      _: :"auth.exportLoginToken",
      api_id: config.api_id,
      api_hash: config.api_hash,
      except_ids: []
    }

    Requests.invoke(ctx.client, request)
  end

  defp step({:ok, %{_: :"auth.loginToken"} = token}, ctx) do
    qr = QrCode.from_tl(token)
    ctx.show.(qr)
    wait = min(until(token.expires), remaining(ctx.deadline))

    if wait_for_scan(ctx.ref, wait) == :scanned or remaining(ctx.deadline) > 0,
      do: next(ctx),
      else: {:error, Telixir.Error.new(:qr_expired, "no QR code was scanned before :timeout")}
  end

  defp step({:ok, %{_: :"auth.loginTokenMigrateTo"} = migrate}, ctx) do
    timeout = max(remaining(ctx.deadline), 10_000)

    with {:ok, _entry} <- Client.migrate(ctx.client, migrate.dc_id, timeout) do
      result = Requests.invoke(ctx.client, %{_: :"auth.importLoginToken", token: migrate.token})
      step(result, ctx)
    end
  end

  defp step({:ok, %{_: :"auth.loginTokenSuccess", authorization: authorization}}, ctx),
    do: logged_in(ctx.client, authorization)

  defp step({:error, %Telixir.Error{type: :session_password_needed}}, ctx) do
    case Requests.invoke(ctx.client, %{_: :"account.getPassword"}) do
      {:ok, state} -> {:password_required, %{hint: state.hint || ""}}
      {:error, error} -> {:error, error}
    end
  end

  defp step({:ok, %{_: other}}, _ctx),
    do: {:error, Telixir.Error.new(:protocol, "unexpected answer #{other}")}

  defp step({:error, error}, _ctx), do: {:error, error}

  defp next(ctx) do
    result = export(ctx)
    step(result, ctx)
  end

  defp logged_in(client, %{_: :"auth.authorization", user: user}) do
    tg_user = Telixir.User.from_tl(user)

    with :ok <- Client.authorized(client, tg_user) do
      {:ok, tg_user}
    end
  end

  defp logged_in(_client, %{_: other}),
    do: {:error, Telixir.Error.new(:protocol, "unexpected authorization #{other}")}

  defp wait_for_scan(ref, wait) do
    receive do
      {:telixir_login_token, ^ref} -> :scanned
    after
      wait -> :expired
    end
  end

  # Milliseconds until the server's `expires` (unix seconds), at least half a second.
  defp until(expires), do: max(expires * 1_000 - System.os_time(:millisecond), 500)

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
