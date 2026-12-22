defmodule Telixir.Client.Telemetry do
  @moduledoc """
  The request events of `Telixir.Telemetry`, shared by the home DC's request path
  (`Telixir.Client.Requests`) and the file DCs' (`Telixir.Client.DcSession`).
  """

  @doc """
  Runs `fun` (a request, retries included) as a `[:telixir, :request, ...]` span with `meta`
  (`:client`, `:dc`, `:method`), adding its `:result` and `:error` on `:stop`.
  """
  @spec span(map(), (-> {:ok, term()} | {:error, Telixir.Error.t()})) ::
          {:ok, term()} | {:error, Telixir.Error.t()}
  def span(meta, fun) do
    :telemetry.span([:telixir, :request], meta, fn ->
      result = fun.()
      {result, Map.merge(meta, outcome(result))}
    end)
  end

  @doc """
  Emits `[:telixir, :request, :retry]`: `request` from client `name` on DC `dc` is sent again after
  `wait` ms, for `reason`, because of `error`.
  """
  @spec retried(
          {term(), pos_integer()},
          Telixir.TL.Api.object(),
          atom(),
          Telixir.Error.t(),
          non_neg_integer()
        ) :: :ok
  def retried({name, dc}, request, reason, %Telixir.Error{type: type}, wait) do
    :telemetry.execute([:telixir, :request, :retry], %{wait: wait}, %{
      client: name,
      dc: dc,
      method: method(request),
      reason: reason,
      error: type
    })
  end

  @doc """
  The TL name of `request`, or `nil`.

      iex> Telixir.Client.Telemetry.method(%{_: :"help.getConfig"})
      :"help.getConfig"
  """
  @spec method(term()) :: atom() | nil
  def method(%{_: name}) when is_atom(name), do: name
  def method(_other), do: nil

  defp outcome({:ok, _result}), do: %{result: :ok, error: nil}
  defp outcome({:error, %Telixir.Error{type: type}}), do: %{result: :error, error: type}
end
