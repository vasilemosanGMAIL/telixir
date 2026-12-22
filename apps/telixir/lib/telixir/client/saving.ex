defmodule Telixir.Client.Saving do
  @moduledoc """
  Saves a client's `Telixir.Storage.Data` (`Telixir.Storage`), from the client's own process. A failed
  save (a full disk, a folder that went away) is logged, without the data: the client keeps
  running on what it has in memory, and the next save writes it all again.
  """

  alias Telixir.Client.Connection
  alias Telixir.Storage.Data

  require Logger

  @doc "Saves `data` to storage and keeps it in the state."
  @spec save(Connection.state(), Data.t()) :: Connection.state()
  def save(%{storage: {module, storage}} = state, data),
    do: saved(state, data, module.save(storage, data))

  @doc """
  Like `save/2`, for the periodic saves of where updates left off (`Telixir.Storage.save_progress/2`:
  a storage may skip the fsync for those).
  """
  @spec save_progress(Connection.state(), Data.t()) :: Connection.state()
  def save_progress(state, data),
    do: saved(state, data, Telixir.Storage.save_progress(state.storage, data))

  defp saved(state, data, :ok), do: %{state | data: data}

  defp saved(state, data, {:error, reason}) do
    warn_unsaved(state, reason)
    %{state | data: data}
  end

  defp warn_unsaved(state, reason) do
    Logger.warning(
      "Telixir client #{inspect(state.config.name)}: saving the session failed " <>
        "(#{describe(reason)}); it's kept in memory and the next save tries again"
    )
  end

  # Only an atom (a file error such as :enospc) or a struct's name: a storage's error term may
  # hold the data it failed to write.
  defp describe(reason) when is_atom(reason), do: inspect(reason)
  defp describe(%{__struct__: struct}), do: inspect(struct)
  defp describe(_reason), do: "an error"
end
