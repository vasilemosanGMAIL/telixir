defmodule Telixir.Location do
  @moduledoc ~S"""
  A location in a message (`Telixir.Message.media`): what a user sends by pressing a
  `Telixir.Button.request_location/1` button, or by sharing a point on the map.

      def handle_message(%Telixir.Message{media: %Telixir.Location{} = at} = msg, _state),
        do: Telixir.reply(msg, MyApp.Listings.near(at.latitude, at.longitude))

    * `latitude`, `longitude` - in degrees
    * `accuracy` - the radius in meters it's accurate to, or `nil` when not given
    * `raw` - the TL `messageMediaGeo`; left out of `inspect/1`

  Live locations and venues keep their TL `MessageMedia` in `media` for now.
  """

  @derive {Inspect, except: [:raw]}
  defstruct [:latitude, :longitude, :accuracy, raw: nil]

  @type t :: %__MODULE__{
          latitude: float(),
          longitude: float(),
          accuracy: pos_integer() | nil,
          raw: map() | nil
        }

  @doc """
  The location of a TL `messageMediaGeo`, or `nil` when it has no point.

  ## Examples

      iex> geo = %{_: :geoPoint, lat: 52.37, long: 4.89, access_hash: 1, accuracy_radius: nil}
      iex> location = Telixir.Location.from_tl(%{_: :messageMediaGeo, geo: geo})
      iex> {location.latitude, location.longitude, location.accuracy}
      {52.37, 4.89, nil}

      iex> Telixir.Location.from_tl(%{_: :messageMediaGeo, geo: %{_: :geoPointEmpty}})
      nil
  """
  @spec from_tl(map()) :: t() | nil
  def from_tl(%{_: :messageMediaGeo, geo: %{_: :geoPoint} = point} = media) do
    %__MODULE__{
      latitude: point.lat,
      longitude: point.long,
      accuracy: Map.get(point, :accuracy_radius),
      raw: media
    }
  end

  def from_tl(%{_: :messageMediaGeo}), do: nil
end
