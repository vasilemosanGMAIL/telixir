defmodule Telixir.Client.Account do
  @moduledoc """
  One account's supervision tree, what `{Telixir, options}` starts: the client
  (`Telixir.Client.Client`, connection and storage), its updates engine (`Telixir.Client.Updates`) and,
  with `:bot_token`, the bot login (`Telixir.Client.BotLogin`), `:rest_for_one`. An engine crash
  restarts only the engine, which catches up by itself; a client crash restarts them all.
  """

  use Supervisor

  alias Telixir.Client.BotLogin
  alias Telixir.Client.Client
  alias Telixir.Client.Config
  alias Telixir.Client.Lookup
  alias Telixir.Client.Updates

  @doc """
  Starts the tree for a checked config. When the client can't start, returns its reason as
  `{:error, reason}` (for example `{:storage, reason}`), as `Telixir.Client.Client.start_link/1` does.
  """
  @spec start_link(Config.t()) :: Supervisor.on_start()
  def start_link(%Config{} = config) do
    case Supervisor.start_link(__MODULE__, config) do
      {:error, {:shutdown, {:failed_to_start_child, _child, reason}}} -> {:error, reason}
      other -> other
    end
  end

  @impl Supervisor
  def init(%Config{} = config) do
    # The pid that Telixir.start_link/1 returns is this supervisor's: it must find the client too.
    :ok = Lookup.register_account(config.name)

    children = [
      %{id: Client, start: {Client, :start_link, [config]}},
      %{id: Updates, start: {Updates, :start_link, [config.name]}}
      | bot_login(config)
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp bot_login(%Config{bot_token: nil}), do: []
  defp bot_login(%Config{} = config), do: [BotLogin.child_spec(config)]
end
