defmodule TelemetryCapture do
  @moduledoc """
  Sends a test the `Telixir.Telemetry` events of one client, as
  `{:telemetry, event, measurements, metadata}`. Handlers are global and the tests run at the
  same time, so events of other clients are left out. Detached when the test ends.
  """

  @doc "Forwards `client`'s events to the calling test."
  @spec attach(term()) :: :ok
  def attach(client) do
    id = {__MODULE__, make_ref()}
    config = {self(), client}
    :ok = :telemetry.attach_many(id, Telixir.Telemetry.events(), &__MODULE__.handle/4, config)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  @spec handle([atom()], map(), map(), {pid(), term()}) :: :ok
  def handle(event, measurements, %{client: client} = meta, {test, client}) do
    send(test, {:telemetry, event, measurements, meta})
    :ok
  end

  def handle(_event, _measurements, _meta, _config), do: :ok
end
