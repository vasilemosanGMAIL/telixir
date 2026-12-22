defmodule Telixir.Auth.QrCode do
  @moduledoc """
  A login QR code from `Telixir.Auth.qr_login/2`: show `url` as a QR code until `expires_at`. The
  user scans it in a logged-in Telegram app (Settings → Devices → Link Desktop Device).
  `inspect/1` hides the url, which carries a short-lived login token.
  """

  @derive {Inspect, except: [:url]}
  @enforce_keys [:url, :expires_at]
  defstruct [:url, :expires_at]

  @type t :: %__MODULE__{url: String.t(), expires_at: DateTime.t()}

  @doc """
  Builds it from a TL `auth.loginToken`.

  ## Examples

      iex> qr = Telixir.Auth.QrCode.from_tl(%{_: :"auth.loginToken", token: <<1, 2, 3>>, expires: 0})
      iex> qr.url
      "tg://login?token=AQID"
      iex> qr.expires_at
      ~U[1970-01-01 00:00:00Z]

  """
  @spec from_tl(%{
          required(:_) => :"auth.loginToken",
          required(:token) => binary(),
          required(:expires) => integer(),
          optional(atom()) => term()
        }) :: t()
  def from_tl(%{_: :"auth.loginToken", token: token, expires: expires}) do
    %__MODULE__{
      url: "tg://login?token=" <> Base.url_encode64(token, padding: false),
      expires_at: DateTime.from_unix!(expires)
    }
  end
end
