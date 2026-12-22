defmodule Telixir.Test.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    Supervisor.start_link([{Telixir.Test.Pacer, name: Telixir.Test.Pacer}],
      strategy: :one_for_one,
      name: Telixir.Test.Supervisor
    )
  end
end
