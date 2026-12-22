defmodule Telixir.User do
  @moduledoc """
  A Telegram user (or bot account).

  `phone` is a secret and `raw` (the TL `user` object) contains it too, so `inspect/1` leaves
  both out. `access_hash` is `nil` for a user seen only in passing (a `min` user, in a big
  group): Telegram accepts that hash nowhere else, so requests use the peer cache's.
  """

  @derive {Inspect, except: [:phone, :raw]}
  defstruct [:id, :first_name, :last_name, :username, :phone, :access_hash, bot?: false, raw: nil]

  @type t :: %__MODULE__{
          id: integer(),
          first_name: String.t() | nil,
          last_name: String.t() | nil,
          username: String.t() | nil,
          phone: String.t() | nil,
          access_hash: integer() | nil,
          bot?: boolean(),
          raw: map() | nil
        }

  @doc """
  Builds a user from a TL `user` object.

  ## Examples

      iex> Telixir.User.from_tl(%{_: :user, id: 7, first_name: "Ana", last_name: nil, username: "ana",
      ...>   phone: "99966", access_hash: 1, flags: []}).first_name
      "Ana"

  """
  @spec from_tl(map()) :: t()
  def from_tl(%{_: :user} = user) do
    %__MODULE__{
      id: user.id,
      first_name: user.first_name,
      last_name: user.last_name,
      username: user.username,
      phone: user.phone,
      access_hash: full_hash(user),
      bot?: Telixir.TL.flag?(user, :bot),
      raw: user
    }
  end

  # A `min` user's hash (seen in a big group) is only valid in that context: Telegram refuses
  # it elsewhere, so it isn't kept (Telixir.Client.Resolver then uses the peer cache).
  defp full_hash(user), do: if(Telixir.TL.flag?(user, :min), do: nil, else: user.access_hash)
end
