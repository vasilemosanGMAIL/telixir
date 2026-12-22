defmodule Telixir.Client.Callbacks do
  @moduledoc """
  The function behind `Telixir.answer/3`: answers a button press (`Telixir.Callback`) with
  `messages.setBotCallbackAnswer`, in the caller's process. `Telixir.Client.CallbackMessage`
  fetches the message it was under.
  """

  alias Telixir.Client.Requests

  @options [:alert, :url, :cache_time, :timeout]

  @doc "See `Telixir.answer/3`."
  @spec answer(Telixir.Callback.t(), String.t() | nil, keyword()) ::
          :ok | {:error, Telixir.Error.t()}
  def answer(%Telixir.Callback{client: client, id: id}, text \\ nil, opts \\ [])
      when is_nil(text) or is_binary(text) do
    opts = Keyword.validate!(opts, @options)
    Enum.each(opts, &check!/1)
    request = request(id, text, opts)

    case Requests.invoke(client, request, timeout: Keyword.get(opts, :timeout, 30_000)) do
      {:ok, _true} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp request(id, text, opts) do
    base = %{
      _: :"messages.setBotCallbackAnswer",
      query_id: id,
      alert: Keyword.get(opts, :alert, false),
      cache_time: Keyword.get(opts, :cache_time, 0)
    }

    base
    |> put_new(:message, text)
    |> put_new(:url, opts[:url])
  end

  defp put_new(request, _key, nil), do: request
  defp put_new(request, key, value), do: Map.put(request, key, value)

  defp check!({:alert, value}) when is_boolean(value), do: :ok
  defp check!({:url, value}) when is_binary(value), do: :ok
  defp check!({:cache_time, value}) when is_integer(value) and value >= 0, do: :ok
  defp check!({:timeout, value}) when is_integer(value) and value > 0, do: :ok
  defp check!({:timeout, :infinity}), do: :ok

  defp check!({key, _value}),
    do: raise(ArgumentError, "invalid #{inspect(key)} for Telixir.answer/3: #{expected(key)}")

  defp expected(:alert), do: "expected a boolean"
  defp expected(:url), do: "expected a string"
  defp expected(:cache_time), do: "expected seconds, a non-negative integer"
  defp expected(:timeout), do: "expected a positive integer (ms) or :infinity"
end
