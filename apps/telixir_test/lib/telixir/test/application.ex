defmodule Telixir.Test.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children = [
      {Telixir.Test.Pacer, name: Telixir.Test.Pacer},
      Telixir.Test.Case.Ready,
      {Telixir.Test.SessionLock, name: Telixir.Test.SessionLock}
    ]

    Supervisor.start_link(children,
      strategy: :one_for_one,
      name: Telixir.Test.Supervisor
    )
  end
end
