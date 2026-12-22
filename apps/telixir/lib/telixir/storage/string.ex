defmodule Telixir.Storage.String do
  @moduledoc """
  A `Telixir.Storage` that starts from a session string (`Telixir.Session.export/2`), for a CI job or
  another node: no file, no database.

      {Telixir.Storage.String, session: System.fetch_env!("TG_SESSION"), key: key}

  Options: `:session` (the string) and `:key` (the 32 bytes it was sealed with), both
  required. A string that doesn't open with the key stops the client with
  `{:storage, :decrypt_failed}`.

  What the client saves afterwards (where its updates stand, keys of other DCs) stays in
  memory, as with `Telixir.Storage.Memory`, and goes away with the client: the string doesn't
  change. Export again to carry that over.

  Peers aren't stored at all: the client's own cache already holds them for its lifetime, and
  a copy here would go away with it, never read back. A restarted client finds them again
  from updates and results.
  """

  @behaviour Telixir.Storage

  alias Telixir.Storage.Memory

  @impl Telixir.Storage
  def init(opts) do
    with {:ok, session, key} <- fetch(opts),
         {:ok, data} <- parse(session, key),
         {:ok, agent} <- Memory.start_link(),
         :ok <- Memory.save(agent, data),
         do: {:ok, agent}
  end

  # Storage errors are reasons, as for the other storages: the error's type.
  defp parse(session, key) do
    case Telixir.Session.parse(session, key: key) do
      {:ok, data} -> {:ok, data}
      {:error, %Telixir.Error{type: reason}} -> {:error, reason}
    end
  end

  defp fetch(opts) do
    case {Keyword.fetch(opts, :session), Keyword.fetch(opts, :key)} do
      {{:ok, session}, {:ok, <<_bytes::256>> = key}} when is_binary(session) ->
        {:ok, session, key}

      _missing ->
        {:error, :session_and_32_byte_key_required}
    end
  end

  @impl Telixir.Storage
  defdelegate load(agent), to: Memory

  @impl Telixir.Storage
  defdelegate save(agent, data), to: Memory
end
