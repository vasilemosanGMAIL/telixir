defmodule Telixir.Client.PeersTest do
  # Stale index rows and the size cap.
  use ExUnit.Case, async: true

  alias Telixir.Client.Peers

  defp user(id, name, phone \\ nil, min \\ false),
    do: %{_: :user, id: id, access_hash: id * 10, username: name, phone: phone, min: min}

  defp store(peers, users), do: Peers.store(peers, %{users: users, chats: []})

  test "renaming a user many times leaves one username and one phone row" do
    peers = Peers.new()

    for round <- 1..10_000,
        do: :ok = store(peers, [user(7, "name#{round}", "3160#{round}")])

    # The peer, its username and its phone.
    assert :ets.info(peers.rows, :size) == 3
    assert Peers.username(peers, "name10000") == {:ok, {:user, 7}}
    assert Peers.username(peers, "name9999") == :error
    assert :ets.lookup(peers.rows, {:username, "name1"}) == []
    assert :ets.lookup(peers.rows, {:phone, "31601"}) == []
  end

  test "a username another peer took stays with it" do
    peers = Peers.new()
    :ok = store(peers, [user(1, "Ana")])
    :ok = store(peers, [user(2, "ana")])
    :ok = store(peers, [user(1, "Bob")])

    assert Peers.username(peers, "ana") == {:ok, {:user, 2}}
    assert Peers.username(peers, "bob") == {:ok, {:user, 1}}
  end

  test "past the cap, min peers go first, then saved ones, never unsaved ones" do
    peers = Peers.new(max_rows: 100)
    :ok = store(peers, for(id <- 1..20, do: user(id, "full#{id}")))
    _saved = Peers.take_changed(peers)
    :ok = store(peers, for(id <- 101..150, do: user(id, nil, nil, true)))
    assert :ets.info(peers.rows, :size) == 90

    # The 6th of these finds the table full: the 50 min peers go, which is enough.
    :ok = store(peers, for(id <- 201..210, do: user(id, "unsaved#{id}")))
    assert :ets.info(peers.rows, :size) == 60
    assert Peers.access_hash(peers, {:user, 101}) == :error
    assert Peers.username(peers, "full1") == {:ok, {:user, 1}}

    :ok = store(peers, for(id <- 301..320, do: user(id, "more#{id}")))
    _saved = Peers.take_changed(peers)
    :ok = store(peers, for(id <- 401..410, do: user(id, "late#{id}")))
    assert :ets.info(peers.rows, :size) <= 100

    # Saved peers went with their index rows; peers waiting to be saved stay.
    rows = :ets.tab2list(peers.rows)
    assert Enum.all?(rows, &consistent?(peers, &1))
    assert Peers.username(peers, "late410") == {:ok, {:user, 410}}
  end

  test "past the cap with every peer unsaved, storing still ends and finds every name" do
    peers = Peers.new(max_rows: 30)
    :ok = store(peers, for(id <- 1..50, do: user(id, "unsaved#{id}")))

    assert :ets.info(peers.rows, :size) == 100

    for id <- 1..50 do
      assert Peers.username(peers, "unsaved#{id}") == {:ok, {:user, id}}
    end
  end

  test "a prune that frees little holds pruning until the next save" do
    peers = Peers.new(max_rows: 30)
    :ok = store(peers, for(id <- 1..20, do: user(id, "unsaved#{id}")))

    # Every peer waits to be saved: the prune freed nothing, so the next ones don't scan.
    assert :ets.member(peers.dirty, :prune_held)
    :ok = store(peers, for(id <- 21..30, do: user(id, "more#{id}")))
    assert :ets.info(peers.rows, :size) == 60

    # Saved, they can go: the next new peer prunes down to 80% again.
    assert length(Peers.take_changed(peers)) == 30
    refute :ets.member(peers.dirty, :prune_held)
    :ok = store(peers, [user(99, "after")])
    assert :ets.info(peers.rows, :size) <= 24
    assert Peers.username(peers, "after") == {:ok, {:user, 99}}
  end

  test "1,200 saved peers over a cap of 1,000: one new peer prunes down to 80%" do
    peers = Peers.new(max_rows: 1_000)

    saved =
      for id <- 1..1_200,
          do: %Telixir.Storage.Peer{type: :user, id: id, access_hash: id, usernames: ["s#{id}"]}

    :ok = Peers.load(peers, saved)
    :ok = store(peers, [user(5_000, "newcomer")])

    assert :ets.info(peers.rows, :size) <= 800
    rows = :ets.tab2list(peers.rows)
    assert Enum.all?(rows, &consistent?(peers, &1))
    assert Peers.username(peers, "newcomer") == {:ok, {:user, 5_000}}
  end

  test "a phone changed to nil removes its index row" do
    peers = Peers.new()
    :ok = store(peers, [user(7, "ana", "31600")])
    assert Peers.phone(peers, "31600") == {:ok, {:user, 7}}

    :ok = store(peers, [user(7, "ana")])
    assert :ets.lookup(peers.rows, {:phone, "31600"}) == []
    assert Peers.phone(peers, "31600") == :error
    assert Peers.username(peers, "ana") == {:ok, {:user, 7}}
  end

  defp consistent?(peers, {{:username, _name}, key}), do: :ets.member(peers.rows, key)
  defp consistent?(peers, {{:phone, _phone}, key}), do: :ets.member(peers.rows, key)
  defp consistent?(_peers, _row), do: true
end
