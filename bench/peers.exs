# The account's peer cache (Telixir.Client.Peers): storing the users and chats that come with every
# update and result, and finding a peer by username or id for a request (Telixir.Peer).
#
#     mix run bench/peers.exs
#
# A batch is what a typical update brings: 5 users and 2 channels. "Previous" is the cache
# before this cache: an ETS insert of {key, hash, min?} per row, every time. Now a row is only
# written when it changed, with its usernames, phone and index rows, and marked for saving.
# Tiny operations run 1,000 times per sample; divide by 1,000 for one operation.

alias Telixir.Client.Peers

user = fn id, name ->
  %{_: :user, id: id, access_hash: id * 10, username: name, phone: "999661#{id}", min: false}
end

channel = fn id -> %{_: :channel, id: id, access_hash: id * 10, username: "ch#{id}"} end

batch = %{
  users: Enum.map(1..5, &user.(&1, "user#{&1}")),
  chats: [channel.(100), channel.(101)]
}

renamed = %{batch | users: Enum.map(1..5, &user.(&1, "renamed#{&1}"))}

previous_store = fn table, %{users: users, chats: chats} ->
  for peer <- users ++ chats,
      do: :ets.insert(table, {{peer._, peer.id}, peer.access_hash, Map.get(peer, :min) == true})
end

times = fn operation -> fn -> Enum.each(1..1000, fn _index -> operation.() end) end end

peers = Peers.new()
:ok = Peers.store(peers, batch)
_changed = Peers.take_changed(peers)
previous = :ets.new(:previous, [:set, :public, read_concurrency: true])
previous_store.(previous, batch)

Benchee.run(
  %{
    "previous: store a batch (insert every row), 1000 ops" =>
      times.(fn -> previous_store.(previous, batch) end),
    "store a batch, unchanged (steady state), 1000 ops" =>
      times.(fn -> Peers.store(peers, batch) end),
    "store a batch, every user renamed, 1000 ops" =>
      times.(fn ->
        :ok = Peers.store(peers, renamed)
        :ok = Peers.store(peers, batch)
      end),
    "find @username and its InputPeer, 1000 ops" =>
      times.(fn ->
        {:ok, key} = Peers.username(peers, "user3")
        {:ok, _input} = Peers.input_peer(peers, key)
      end),
    "find an id's InputPeer, 1000 ops" =>
      times.(fn -> {:ok, _input} = Peers.input_peer(peers, {:channel, 100}) end),
    # A cache at its cap. The 1,000 new peers past it drop the saved ones, in
    # batches, from 3,000 rows down to 2,400.
    "1000 new peers into a full cache (max_rows 3000)" => fn ->
      full = Peers.new(max_rows: 3000)
      :ok = Peers.store(full, %{users: Enum.map(1..1000, &user.(&1, "u#{&1}")), chats: []})
      _saved = Peers.take_changed(full)
      :ok = Peers.store(full, %{users: Enum.map(1001..2000, &user.(&1, "u#{&1}")), chats: []})
      :ets.delete(full.rows)
      :ets.delete(full.dirty)
    end,
    "take 1000 changed rows" => fn ->
      many = %{users: Enum.map(1..1000, &user.(&1 + 10_000, "u#{&1}")), chats: []}
      fresh = Peers.new()
      :ok = Peers.store(fresh, many)
      1000 = length(Peers.take_changed(fresh))
      :ets.delete(fresh.rows)
      :ets.delete(fresh.dirty)
    end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
