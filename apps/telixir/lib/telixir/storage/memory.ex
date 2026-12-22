defmodule Telixir.Storage.Memory do
  @moduledoc """
  In-memory `Telixir.Storage`, with peers.

  Without options, the data lives in an `Agent` linked to the client and goes away with it.
  Pass `agent: pid` (from `start_link/0`) to keep it across client restarts:

      {:ok, agent} = Telixir.Storage.Memory.start_link()
      {Telixir, name: :test_account, storage: {Telixir.Storage.Memory, agent: agent}, ...}

  The agent holds `%{data: Telixir.Storage.Data.t() | nil, peers: %{{type, id} => peer}}`.
  """

  @behaviour Telixir.Storage

  @doc "Starts an agent that holds the data."
  @spec start_link() :: Agent.on_start()
  def start_link, do: Agent.start_link(fn -> %{data: nil, peers: %{}} end)

  @impl Telixir.Storage
  def init(opts) do
    case Keyword.fetch(opts, :agent) do
      {:ok, agent} -> {:ok, agent}
      :error -> start_link()
    end
  end

  @impl Telixir.Storage
  def load(agent), do: {:ok, Agent.get(agent, & &1.data)}

  @impl Telixir.Storage
  def save(agent, data), do: Agent.update(agent, &%{&1 | data: data})

  @impl Telixir.Storage
  def load_peers(agent), do: {:ok, Agent.get(agent, &Map.values(&1.peers))}

  @impl Telixir.Storage
  def put_peers(agent, peers) do
    Agent.update(agent, fn state ->
      %{state | peers: Enum.reduce(peers, state.peers, &Map.put(&2, {&1.type, &1.id}, &1))}
    end)
  end

  @impl Telixir.Storage
  def clear_peers(agent), do: Agent.update(agent, &%{&1 | peers: %{}})
end
