defmodule Telixir.Client.BotLogin do
  @moduledoc """
  The bot login a client started with `:bot_token` does by itself: the last process of its
  account's tree. It logs in (`Telixir.Auth.login/2`), retrying transient failures (network,
  timeouts, server errors, flood waits) with a backoff that starts at the client's
  `:server_error_backoff` and doubles up to a minute, and then stops.

  A failure that retrying can't fix (a wrong or revoked token, a session that belongs to
  another account) is logged as an error, by its type, and the process stops without being
  restarted: the client keeps running, logged out. Neither the token nor any message text is
  ever logged.
  """

  alias Telixir.Client.Config

  require Logger

  @max_backoff 60_000
  # Errors that end the attempts: retrying sends the same token for the same answer.
  @transient [:network, :timeout, :not_started, :overloaded, :flood_wait, :flood_premium_wait]

  @doc "The child spec: restarted only if it crashes."
  @spec child_spec(Config.t()) :: Supervisor.child_spec()
  def child_spec(%Config{} = config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config]},
      restart: :transient
    }
  end

  @doc "Starts logging in, in its own process."
  @spec start_link(Config.t()) :: {:ok, pid()}
  def start_link(%Config{} = config) do
    backoff = max(config.server_error_backoff, 1)
    pid = :proc_lib.spawn_link(fn -> run(config, backoff) end)
    {:ok, pid}
  end

  @doc """
  Whether `error` is worth another attempt: a network or server problem, or a flood wait,
  but not a wrong token or a session of another account.
  """
  @spec transient?(Telixir.Error.t()) :: boolean()
  def transient?(%Telixir.Error{type: type}) when type in @transient, do: true
  def transient?(%Telixir.Error{} = error), do: Telixir.Error.server_error?(error)

  defp run(config, backoff) do
    case Telixir.Auth.login(config.name, bot_token: config.bot_token) do
      {:ok, _bot} -> :ok
      {:error, error} -> failed(config, backoff, error)
    end
  end

  defp failed(config, backoff, error) do
    if transient?(error) do
      pause = pause(backoff, error)

      Logger.warning(
        "Telixir client #{inspect(config.name)}: bot login failed (#{inspect(error.type)}); " <>
          "retrying in #{pause} ms"
      )

      Process.sleep(pause)
      run(config, min(backoff * 2, @max_backoff))
    else
      Logger.error(
        "Telixir client #{inspect(config.name)}: bot login failed (#{inspect(error.type)}); " <>
          "not retried, the client stays logged out"
      )
    end
  end

  defp pause(_backoff, %Telixir.Error{type: :flood_wait, value: seconds})
       when is_integer(seconds),
       do: seconds * 1_000

  defp pause(backoff, _error), do: backoff
end
