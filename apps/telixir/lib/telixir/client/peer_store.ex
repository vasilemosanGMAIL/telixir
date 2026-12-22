defmodule Telixir.Client.PeerStore do
  @moduledoc """
  The client's use of its storage's peer callbacks (`Telixir.Storage`): the peer cache is only a
  cache, so a storage that fails to load, save or clear it is logged and the client goes on
  (an empty cache fills again from Telegram's answers). The session data, by contrast, stops
  the client when it can't be stored.

  Logs name the operation and the error's kind, never peers (phones, usernames).
  """

  require Logger

  @typedoc "Saved peers (`t:Telixir.Storage.peers/0`)."
  @type peers :: Telixir.Storage.peers()

  @doc "The saved peers, or none when the storage fails."
  @spec load(Telixir.Storage.storage()) :: peers()
  def load(storage) do
    case Telixir.Storage.load_peers(storage) do
      {:ok, peers} ->
        peers

      {:error, reason} ->
        warn("load", reason)
        []
    end
  end

  @doc "Saves changed peers; a failure is logged."
  @spec put(Telixir.Storage.storage(), peers()) :: :ok
  def put(storage, peers) do
    case Telixir.Storage.put_peers(storage, peers) do
      :ok -> :ok
      {:error, reason} -> warn("save", reason)
    end
  end

  @doc "Forgets the saved peers (on logout); a failure is logged."
  @spec clear(Telixir.Storage.storage()) :: :ok
  def clear(storage) do
    case Telixir.Storage.clear_peers(storage) do
      :ok -> :ok
      {:error, reason} -> warn("clear", reason)
    end
  end

  defp warn(what, reason) do
    Logger.warning(
      "Telixir: couldn't #{what} the peer cache in storage (#{kind(reason)}); the client goes on, " <>
        "and the cache fills again from Telegram's answers"
    )
  end

  defp kind(reason) when is_atom(reason), do: inspect(reason)
  defp kind(%{__exception__: true, __struct__: name}), do: inspect(name)
  defp kind(_other), do: "an error"
end
