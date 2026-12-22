defmodule Telixir.Test.Fake.Watchers do
  @moduledoc """
  The test processes waiting on a `Telixir.Test.Fake.Server` assertion, each monitored: after each
  change every watcher gets `:telixir_fake_changed`, and a watcher that exits is dropped.
  """

  @typedoc "Watching pids and their monitors."
  @type t :: %{pid() => reference()}

  @doc "No watchers."
  @spec new() :: %{}
  def new, do: %{}

  @doc "Adds `pid`, once."
  @spec watch(t(), pid()) :: t()
  def watch(watchers, pid) when is_map_key(watchers, pid), do: watchers
  def watch(watchers, pid), do: Map.put(watchers, pid, Process.monitor(pid))

  @doc "Removes `pid`, if it's there."
  @spec unwatch(t(), pid()) :: t()
  def unwatch(watchers, pid) do
    case Map.pop(watchers, pid) do
      {nil, same} ->
        same

      {ref, others} ->
        true = Process.demonitor(ref, [:flush])
        others
    end
  end

  @doc "Drops a watcher that went down (its monitor fired)."
  @spec down(t(), pid()) :: t()
  def down(watchers, pid), do: Map.delete(watchers, pid)

  @doc "Tells every watcher something changed."
  @spec notify(t()) :: :ok
  def notify(watchers) do
    for {pid, _ref} <- watchers, do: send(pid, :telixir_fake_changed)
    :ok
  end
end
