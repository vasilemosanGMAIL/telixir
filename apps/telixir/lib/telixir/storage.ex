defmodule Telixir.Storage do
  @moduledoc """
  Where a client keeps what it needs to come back logged in: its home DC, the auth key of each
  DC it talked to, and the logged-in user's id.

  Auth keys are as good as a password. Implementations must keep them secret (encrypted at
  rest, never logged). Built in:

    * `Telixir.Storage.Memory` - in memory, optionally shared through an `Agent` so a restarted
      client finds it; for tests and short-lived clients
    * `Telixir.Storage.File` - one file per account, encrypted with AES-256-GCM
    * `Telixir.Storage.String` - from a session string (`Telixir.Session.export/2`), for CI or another
      node; what changes afterwards stays in memory

  A custom storage (an Ecto table, a vault) implements the three required callbacks; `save/2`
  gets the whole `Telixir.Storage.Data` each time.

  While updates come in, the client saves where it left off in them (`Telixir.Storage.Data`'s
  `updates`) every 5 seconds at most. Those saves go to the optional `c:save_progress/2`
  when the storage has it, and to `c:save/2` otherwise. A storage can make them cheaper
  there, for example without waiting for the disk: a position lost in a crash only means the
  client asks Telegram for a little more of what it missed.

  ## Peers

  The account's peer cache (`Telixir.Peer`: access hashes, usernames, phones) is saved through
  three optional callbacks. Without them, peers are kept in memory only and found again from
  updates and results after a restart, so ids that came from an earlier run may need a
  username or phone first.

    * `c:load_peers/1` - every saved peer, when the client starts
    * `c:put_peers/2` - the peers that changed (add or replace by `type` and `id`), at most
      every 30 seconds and when the client stops
    * `c:clear_peers/1` - forget them all (on logout: access hashes belong to the account)

  An Ecto storage would upsert `put_peers/2` rows into a table keyed by `{type, id}`. Peers
  hold phones, so keep them as secret as the rest.
  """

  alias Telixir.Storage.Data
  alias Telixir.Storage.Peer

  @typedoc "Implementation state, from `c:init/1`."
  @type state :: term()

  @doc "Prepares the storage from its options."
  @callback init(keyword()) :: {:ok, state()} | {:error, term()}

  @doc "Loads the saved data, or `nil` when there is none yet."
  @callback load(state()) :: {:ok, Data.t() | nil} | {:error, term()}

  @doc "Saves the data, replacing what was there."
  @callback save(state(), Data.t()) :: :ok | {:error, term()}

  @doc """
  Saves the data when only its `updates` position changed since the last save (optional;
  `c:save/2` otherwise). It may skip what makes a save survive a power loss.
  """
  @callback save_progress(state(), Data.t()) :: :ok | {:error, term()}

  @doc "Loads every saved peer (see Peers above)."
  @callback load_peers(state()) :: {:ok, [Peer.t()]} | {:error, term()}

  @doc "Adds or replaces the given peers, by `type` and `id`."
  @callback put_peers(state(), [Peer.t()]) :: :ok | {:error, term()}

  @doc "Forgets every saved peer."
  @callback clear_peers(state()) :: :ok | {:error, term()}

  @optional_callbacks save_progress: 2, load_peers: 1, put_peers: 2, clear_peers: 1

  @typedoc "Saved peers."
  @type peers :: [Peer.t()]

  @typedoc "A storage in use: its module and the state from `c:init/1`."
  @type storage :: {module(), state()}

  @doc "Calls `c:save_progress/2` when `module` implements it; `c:save/2` otherwise."
  @spec save_progress(storage(), Data.t()) :: :ok | {:error, term()}
  def save_progress({module, state}, data) do
    if function_exported?(module, :save_progress, 2),
      do: module.save_progress(state, data),
      else: module.save(state, data)
  end

  @doc "Calls `c:load_peers/1` when `module` implements it; `{:ok, []}` otherwise."
  @spec load_peers(storage()) :: {:ok, [Peer.t()]} | {:error, term()}
  def load_peers({module, state}) do
    if function_exported?(module, :load_peers, 1), do: module.load_peers(state), else: {:ok, []}
  end

  @doc "Calls `c:put_peers/2` when `module` implements it; `:ok` otherwise."
  @spec put_peers(storage(), [Peer.t()]) :: :ok | {:error, term()}
  def put_peers({module, state}, peers) do
    if function_exported?(module, :put_peers, 2), do: module.put_peers(state, peers), else: :ok
  end

  @doc "Calls `c:clear_peers/1` when `module` implements it; `:ok` otherwise."
  @spec clear_peers(storage()) :: :ok | {:error, term()}
  def clear_peers({module, state}) do
    if function_exported?(module, :clear_peers, 1), do: module.clear_peers(state), else: :ok
  end
end

defmodule Telixir.Storage.Data do
  @moduledoc """
  What `Telixir.Storage` keeps for one account. `inspect/1` hides the auth keys.
  """

  @derive {Inspect, only: [:dc, :test, :user_id]}
  defstruct version: 1,
            dc: nil,
            test: false,
            addresses: %{},
            auth_keys: %{},
            user_id: nil,
            updates: nil

  @typedoc """
  Where the updates engine (`Telixir.Client.Updates`) left off: the sequences of
  [Telegram's updates](https://core.telegram.org/api/updates), each followed channel's `pts`
  and access hash by channel id (absent in data saved before channels were followed). `nil`
  until the first sync.
  """
  @type updates_state :: %{
          required(:pts) => integer(),
          required(:qts) => integer(),
          required(:seq) => integer(),
          required(:date) => integer(),
          optional(:channels) => %{integer() => integer()},
          optional(:channel_hashes) => %{integer() => integer()}
        }

  @typedoc "Saved per-account data."
  @type t :: %__MODULE__{
          version: pos_integer(),
          dc: pos_integer() | nil,
          test: boolean(),
          addresses: %{pos_integer() => {:inet.ip_address(), :inet.port_number()}},
          auth_keys: %{pos_integer() => Telixir.MTProto.Handshake.result()},
          user_id: integer() | nil,
          updates: updates_state() | nil
        }
end
