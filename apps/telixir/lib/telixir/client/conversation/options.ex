defmodule Telixir.Client.Conversation.Options do
  @moduledoc "The options of `Telixir.conversation/4`, checked, with their defaults."

  @options [:timeout, :total_timeout, :max_messages, :handlers]

  @type t :: %{
          timeout: pos_integer(),
          total_timeout: timeout(),
          max_messages: pos_integer(),
          handlers: :skip | :also
        }

  @doc "Checks `opts`, raising `ArgumentError` for an unknown or bad one, and fills defaults."
  @spec new!(keyword()) :: t()
  def new!(opts) do
    opts = Keyword.validate!(opts, @options)
    Enum.each(opts, &check!/1)

    %{
      timeout: Keyword.get(opts, :timeout, 30_000),
      total_timeout: Keyword.get(opts, :total_timeout, :infinity),
      max_messages: Keyword.get(opts, :max_messages, 100),
      handlers: if(Keyword.get(opts, :handlers, :skip) == :also, do: :also, else: :skip)
    }
  end

  defp check!({key, value})
       when key in [:timeout, :max_messages] and is_integer(value) and value > 0,
       do: :ok

  defp check!({:total_timeout, value})
       when value == :infinity or (is_integer(value) and value > 0),
       do: :ok

  defp check!({:handlers, value}) when value in [:skip, :also], do: :ok

  defp check!({key, _value}) do
    raise ArgumentError, "invalid #{inspect(key)} for Telixir.conversation/4: #{expected(key)}"
  end

  defp expected(:handlers), do: "expected :skip or :also"
  defp expected(:total_timeout), do: "expected a positive integer (ms) or :infinity"
  defp expected(_count), do: "expected a positive integer"
end
