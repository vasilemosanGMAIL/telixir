defmodule Telixir.Client.Application do
  @moduledoc false

  use Application

  alias Telixir.Client.Conversations

  @impl Application
  def start(_type, _args) do
    # Clients register here under their `:name`; the value is the ready session (see
    # `Telixir.Client.Client`), read by callers without a process hop. Update subscribers register
    # in Telixir.Client.Subscribers.
    children =
      [{Registry, keys: :unique, name: Telixir.Client.Registry}, Telixir.Client.Subscribers] ++
        Conversations.children()

    Supervisor.start_link(children, strategy: :one_for_one, name: Telixir.Client.Supervisor)
  end
end
