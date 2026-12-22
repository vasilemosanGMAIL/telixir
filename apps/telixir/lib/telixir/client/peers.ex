defmodule Telixir.Client.Peers do
  @moduledoc """
  One account's peer cache: the `access_hash` of every user and channel the account has seen,
  which requests about them need (`inputPeerUser`, `inputChannel`, ...), and the usernames
  and phones they're found by (`Telixir.Peer`).

  Two ETS `:set` tables owned by the account's updates engine (`Telixir.Client.Updates`), `:public`
  so whoever holds a result writes it in place, without a process hop: the engine for updates
  and differences, the caller for request results (`Telixir.Client.Requests`). Any process reads
  them through `Telixir.Client.Lookup.peers/1`.

  `:public` is no wider than needed. `:protected` would only stop other processes writing:
  reading, which is what exposes access hashes and phones, stays open to any process either
  way. `:private` would send every lookup and every request's peers through the engine's
  mailbox. Code in the same node can read any process's state anyway (`:sys.get_state/1`),
  so the boundary that keeps these secrets is the node: they're never logged, never shown by
  `inspect/1`, and saved encrypted (`Telixir.Storage`).

    * `rows` - `{{:user | :channel, id}, access_hash, min?, usernames, phone}`, with the
      usernames as Telegram sends them, plus index rows `{{:username, lowercase}, key}` and
      `{{:phone, phone}, key}`. A `min` peer (seen only
      inside a group, with a hash that doesn't work on its own) never replaces a full one, and
      isn't indexed. When a peer's usernames or phone change, its old index rows go; a lookup
      still checks the peer has the name, as another peer may have taken it meanwhile. Basic
      groups need no hash and aren't stored.
    * `dirty` - the keys of rows changed since the last save, a `:pending` marker and maybe a
      `:prune_held` one (below). The writer that sets `:pending` sends the owner
      `:peers_changed`, once until the owner takes the changes (`take_changed/1`) and saves
      them with `Telixir.Storage`.

  A row is only written when it differs from the stored one, so the same users arriving with
  every update cost one lookup and a compare each; usernames are only lowercased for the
  index, when a row changes (`bench/peers.exs`).

  **The table is capped** at `:max_rows` (300,000 rows by default: 100,000 peers with a
  username and a phone take about 50 MB), so a bot in huge groups, or someone flooding it with
  new users, can't grow it without bound. Past the cap, a new peer first drops the `min`
  peers (they only work inside their group, and come again with its next message), then,
  if still over 90%, peers already saved (not waiting to be), with their index rows, down to
  80%. A dropped peer is found again from the next update or result that names it, or by
  username.

  A prune that leaves the table over 90% (nearly every peer waits to be saved) sets
  `:prune_held`: until the next save, new peers don't prune again, as each would scan the
  whole table (34 ms at 300,000 rows) and free nothing. The table can pass the cap until then,
  by what arrives in at most 30 seconds.
  """

  alias Telixir.Storage.Peer

  @enforce_keys [:rows, :dirty, :owner]
  defstruct [:rows, :dirty, :owner, max_rows: 300_000]

  @typedoc "An account's peer cache."
  @type t :: %__MODULE__{
          rows: :ets.tid(),
          dirty: :ets.tid(),
          owner: pid(),
          max_rows: pos_integer()
        }

  @typedoc "A cached peer."
  @type key :: {:user | :channel, integer()}

  @doc "A new, empty cache owned by the calling process. Option: `:max_rows` (see above)."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    max_rows = Keyword.get(opts, :max_rows, 300_000)
    rows = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    # No write_concurrency: a row is marked dirty only when it changed, which is rare, and
    # the option costs about 11.5 KB per table even when empty (24 schedulers: 14,016 bytes
    # against 2,480 for a plain set), per account. `rows` keeps read_concurrency (1.7 KB):
    # every request that names a peer reads it, from the caller's process.
    dirty = :ets.new(__MODULE__.Dirty, [:set, :public])
    %__MODULE__{rows: rows, dirty: dirty, owner: self(), max_rows: max_rows}
  end

  @doc """
  Stores the users and chats of `object` (any result that lists `users` and `chats`); other
  objects are ignored.

  ## Examples

      iex> peers = Telixir.Client.Peers.new()
      iex> user = %{_: :user, id: 7, access_hash: 70, username: "Ana"}
      iex> Telixir.Client.Peers.store(peers, %{users: [user], chats: []})
      :ok
      iex> Telixir.Client.Peers.access_hash(peers, {:user, 7})
      {:ok, 70}
      iex> Telixir.Client.Peers.username(peers, "ana")
      {:ok, {:user, 7}}

  """
  @spec store(t(), term()) :: :ok
  def store(peers, %{users: users, chats: chats}) when is_list(users) and is_list(chats) do
    Enum.each(users, &put(peers, &1))
    Enum.each(chats, &put(peers, &1))
  end

  def store(_peers, _object), do: :ok

  @doc "Forgets every peer (on logout: access hashes belong to the account)."
  @spec clear(t()) :: :ok
  def clear(peers) do
    true = :ets.delete_all_objects(peers.rows)
    true = :ets.delete_all_objects(peers.dirty)
    :ok
  end

  @doc "Puts saved peers back (when the engine starts), without marking them changed."
  @spec load(t(), [Peer.t()]) :: :ok
  def load(peers, saved) do
    Enum.each(saved, fn %Peer{} = peer ->
      insert(
        peers,
        {{peer.type, peer.id}, peer.access_hash, peer.min?, peer.usernames, peer.phone}
      )
    end)
  end

  @doc """
  The rows changed since the last call, to save. Takes the `:pending` marker first, so a change
  made while this runs either is taken here or sends `:peers_changed` again.
  """
  @spec take_changed(t()) :: [Peer.t()]
  def take_changed(peers) do
    true = :ets.delete(peers.dirty, :pending)
    # Once these are saved, they can be dropped: pruning may free room again.
    true = :ets.delete(peers.dirty, :prune_held)

    for {key} <- :ets.tab2list(peers.dirty),
        key not in [:pending, :prune_held],
        [_taken] <- [:ets.take(peers.dirty, key)],
        [row] <- [:ets.lookup(peers.rows, key)],
        do: to_peer(row)
  end

  @doc """
  Adds `:channel_hashes` to the updates engine's saved state: the full access hashes of its
  followed channels (those the cache has), so their differences can be fetched after a
  restart, even with a storage that doesn't save peers.
  """
  @spec with_channel_hashes(t(), Telixir.Storage.Data.updates_state()) ::
          Telixir.Storage.Data.updates_state()
  def with_channel_hashes(peers, %{channels: channels} = saved) do
    hashes =
      for {id, _pts} <- channels,
          [{_key, hash, false, _names, _phone}] <- [:ets.lookup(peers.rows, {:channel, id})],
          into: %{},
          do: {id, hash}

    Map.put(saved, :channel_hashes, hashes)
  end

  @doc """
  Puts the channel access hashes of a saved state back (when the engine starts); known peers
  stay.
  """
  @spec restore_channels(t(), Telixir.Storage.Data.updates_state()) :: :ok
  def restore_channels(peers, saved) do
    saved
    |> Map.get(:channel_hashes, %{})
    |> Enum.each(fn {id, hash} ->
      :ets.insert_new(peers.rows, {{:channel, id}, hash, false, [], nil})
    end)
  end

  @doc "The access hash of a cached user or channel."
  @spec access_hash(t(), key()) :: {:ok, integer()} | :error
  def access_hash(peers, key) do
    case :ets.lookup(peers.rows, key) do
      [{^key, hash, _min, _names, _phone}] -> {:ok, hash}
      [] -> :error
    end
  end

  @doc "The `inputChannel` of a cached channel (not a `min` one), for channel requests."
  @spec input_channel(t(), integer()) :: {:ok, map()} | :error
  def input_channel(peers, channel_id) do
    case full_hash(peers, {:channel, channel_id}) do
      {:ok, hash} -> {:ok, %{_: :inputChannel, channel_id: channel_id, access_hash: hash}}
      :error -> :error
    end
  end

  @doc """
  The `InputPeer` of a user or channel the cache knows in full (not `min`), or of a basic
  group, which needs no hash.
  """
  @spec input_peer(t(), {Telixir.Peer.kind(), integer()}) :: {:ok, map()} | :error
  def input_peer(_peers, {:chat, id}), do: {:ok, %{_: :inputPeerChat, chat_id: id}}

  def input_peer(peers, {:user, id} = key) do
    with {:ok, hash} <- full_hash(peers, key),
         do: {:ok, %{_: :inputPeerUser, user_id: id, access_hash: hash}}
  end

  def input_peer(peers, {:channel, id} = key) do
    with {:ok, hash} <- full_hash(peers, key),
         do: {:ok, %{_: :inputPeerChannel, channel_id: id, access_hash: hash}}
  end

  @doc "The cached peer that has `username` now (lowercase, without `@`)."
  @spec username(t(), String.t()) :: {:ok, key()} | :error
  def username(peers, name) do
    with [{_index, key}] <- :ets.lookup(peers.rows, {:username, name}),
         [{^key, _hash, false, names, _phone}] <- :ets.lookup(peers.rows, key),
         true <- Enum.any?(names, &(String.downcase(&1, :ascii) == name)) do
      {:ok, key}
    else
      _missing_or_moved -> :error
    end
  end

  @doc "The cached user with phone number `phone` (digits only)."
  @spec phone(t(), String.t()) :: {:ok, key()} | :error
  def phone(peers, phone) do
    with [{_index, key}] <- :ets.lookup(peers.rows, {:phone, phone}),
         [{^key, _hash, false, _names, ^phone}] <- :ets.lookup(peers.rows, key) do
      {:ok, key}
    else
      _missing_or_changed -> :error
    end
  end

  defp full_hash(peers, key) do
    case :ets.lookup(peers.rows, key) do
      [{_key, hash, false, _names, _phone}] -> {:ok, hash}
      _min_or_missing -> :error
    end
  end

  defp put(peers, %{_: :user, id: id, access_hash: hash} = user) when is_integer(hash),
    do: changed(peers, {{:user, id}, hash, min?(user), usernames(user), Map.get(user, :phone)})

  defp put(peers, %{_: kind, id: id, access_hash: hash} = channel)
       when kind in [:channel, :channelForbidden] and is_integer(hash),
       do: changed(peers, {{:channel, id}, hash, min?(channel), usernames(channel), nil})

  defp put(_peers, _peer_without_hash), do: :ok

  defp changed(peers, {key, _hash, min?, _names, _phone} = row) do
    case :ets.lookup(peers.rows, key) do
      [^row] ->
        :ok

      # A min peer's hash only works inside its group: keep the full one.
      [{_key, _hash, false, _names, _phone}] when min? ->
        :ok

      [old] ->
        :ok = unindex(peers, old, row)
        :ok = insert(peers, row)
        mark(peers, key)

      [] ->
        :ok = room(peers)
        :ok = insert(peers, row)
        mark(peers, key)
    end
  end

  # The index rows of `old` that `new` doesn't have any more; only those still pointing at
  # this peer (another may have the name now).
  defp unindex(_peers, {_key, _hash, true, _names, _phone}, _new), do: :ok

  defp unindex(
         peers,
         {key, _hash, false, names, phone},
         {key, _new_hash, _min, new_names, new_phone}
       ) do
    kept = for name <- new_names, do: String.downcase(name, :ascii)

    for name <- names,
        lower = String.downcase(name, :ascii),
        lower not in kept,
        do: :ets.delete_object(peers.rows, {{:username, lower}, key})

    _gone =
      if phone && phone != new_phone, do: :ets.delete_object(peers.rows, {{:phone, phone}, key})

    :ok
  end

  # Past the cap: min peers first, then saved full ones, down to 80% (see the moduledoc).
  defp room(peers) do
    full? = :ets.info(peers.rows, :size) >= peers.max_rows
    if full? and not :ets.member(peers.dirty, :prune_held), do: prune(peers), else: :ok
  end

  defp prune(peers) do
    _dropped = :ets.select_delete(peers.rows, [{{:_, :_, true, :_, :_}, [], [true]}])
    size = :ets.info(peers.rows, :size)

    if size > div(peers.max_rows * 9, 10) do
      saved = :ets.select(peers.rows, [{{{:_, :_}, :_, false, :_, :_}, [], [:"$_"]}], 1000)
      :ok = drop_saved(saved, peers, div(peers.max_rows * 8, 10))
      hold_if_full(peers)
    else
      :ok
    end
  end

  # Little was saved to drop: wait for the next save before scanning again.
  defp hold_if_full(peers) do
    if :ets.info(peers.rows, :size) > div(peers.max_rows * 9, 10),
      do: true = :ets.insert(peers.dirty, {:prune_held})

    :ok
  end

  # In batches of 1,000 full peers, until the table is down to `target` rows.
  defp drop_saved({found, more}, peers, target) do
    Enum.each(found, &drop(peers, &1))

    if :ets.info(peers.rows, :size) > target,
      do: drop_saved(:ets.select(more), peers, target),
      else: :ok
  end

  defp drop_saved(:"$end_of_table", _peers, _target), do: :ok

  # A peer waiting to be saved stays.
  defp drop(peers, {key, _hash, false, _names, _phone} = row) do
    if :ets.member(peers.dirty, key) do
      :ok
    else
      :ok = unindex(peers, row, {key, nil, false, [], nil})
      true = :ets.delete(peers.rows, key)
      :ok
    end
  end

  defp insert(peers, {key, _hash, min?, names, phone} = row) do
    true = :ets.insert(peers.rows, row)
    if min?, do: :ok, else: index(peers, key, names, phone)
  end

  defp index(peers, key, names, phone) do
    Enum.each(names, &:ets.insert(peers.rows, {{:username, String.downcase(&1, :ascii)}, key}))
    _indexed = if phone, do: :ets.insert(peers.rows, {{:phone, phone}, key})
    :ok
  end

  # The first change since the last save tells the owner, so it can schedule one.
  defp mark(peers, key) do
    true = :ets.insert(peers.dirty, {key})
    _told = if :ets.insert_new(peers.dirty, {:pending}), do: send(peers.owner, :peers_changed)
    :ok
  end

  defp min?(peer), do: Telixir.TL.flag?(peer, :min)

  # `usernames` (collectible usernames) lists the main one too, when present. Kept as sent:
  # lowercasing every user of every update would cost more than the lookup.
  defp usernames(%{usernames: [_first | _rest] = names}),
    do: for(%{username: name, active: true} <- names, do: name)

  defp usernames(%{username: name}) when is_binary(name), do: [name]
  defp usernames(_peer), do: []

  defp to_peer({{type, id}, hash, min?, names, phone}) do
    %Peer{type: type, id: id, access_hash: hash, min?: min?, usernames: names, phone: phone}
  end
end
