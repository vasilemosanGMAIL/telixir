defmodule Telixir.Storage.Peer do
  @moduledoc """
  One saved entry of an account's peer cache, as `Telixir.Storage` peer callbacks receive it: what
  a request needs to name the user or channel (its access hash), and the usernames and phone
  it's found by.

  `phone` is a secret, so `inspect/1` leaves it out. Access hashes belong to the account: a
  storage keeps them with the session, and they're cleared when it logs out.
  """

  @derive {Inspect, except: [:phone]}
  @enforce_keys [:type, :id, :access_hash]
  defstruct [:type, :id, :access_hash, min?: false, usernames: [], phone: nil]

  @type t :: %__MODULE__{
          type: :user | :channel,
          id: integer(),
          access_hash: integer(),
          min?: boolean(),
          usernames: [String.t()],
          phone: String.t() | nil
        }
end
