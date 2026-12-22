defmodule Telixir.Client.LoginToken do
  @moduledoc """
  Recognises `updateLoginToken` (a QR login code was scanned) in raw update bytes, for
  `Telixir.Client.Client.watch_login_token/1`. Until the updates engine exists, it's the only update
  the client looks at, and only while someone is watching.
  """

  alias Telixir.TL.Api

  @update_login_token <<0x564FE691::little-32>>

  @doc """
  Whether `body` (a raw `Updates` message) carries `updateLoginToken`. A cheap byte match
  comes first; a decode then confirms it, since the bytes could also be inside a text.
  """
  @spec update?(binary()) :: boolean()
  def update?(body), do: :binary.match(body, @update_login_token) != :nomatch and decoded?(body)

  defp decoded?(body) do
    case Api.decode(body) do
      {:ok, updates} -> login_token?(updates)
      {:error, _reason} -> false
    end
  end

  defp login_token?(%{_: :updateShort, update: update}), do: login_token?(update)
  defp login_token?(%{_: :updateLoginToken}), do: true

  defp login_token?(%{_: name, updates: updates}) when name in [:updates, :updatesCombined],
    do: Enum.any?(updates, &login_token?/1)

  defp login_token?(_other), do: false
end
