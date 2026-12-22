# Cost of the updates engine per update: decoding the bytes the session hands over, and
# Telixir.Client.Updates.Sync putting the update in order (no process, no socket).
#
#     mix run bench/updates_engine.exs
#
# 1,000 new-message updates (updateShort, pts_count 1, a 100-character text), sent as bytes
# like the server's, either in order or shuffled within windows of 8 (late packets), which
# exercises the pending map of Telixir.Client.Updates.Box.
#
# Channels: 1,000 updateNewChannelMessage posts spread over 100 channels (an `updates`
# container each, with its channel in `chats`, as Telegram sends them), each also stored in
# the peer cache (Telixir.Client.Peers), as the engine does.
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)

alias Telixir.Client.Peers
alias Telixir.Client.Updates.Sync

n = 1_000
start = %{pts: 0, qts: 0, seq: 0, date: 0}

message = fn id ->
  %{
    _: :message,
    id: id,
    peer_id: %{_: :peerUser, user_id: 7},
    date: 0,
    message: String.duplicate("x", 100)
  }
end

bodies =
  for pts <- 1..n do
    update = %{_: :updateNewMessage, message: message.(pts), pts: pts, pts_count: 1}
    %{_: :updateShort, update: update, date: 0} |> Telixir.TL.Api.encode() |> IO.iodata_to_binary()
  end

shuffled = bodies |> Enum.chunk_every(8) |> Enum.flat_map(&Enum.shuffle/1)

channels = 100

channel_bodies =
  for n <- 0..(n - 1) do
    channel = rem(n, channels) + 1
    pts = div(n, channels) + 1
    peer = %{_: :peerChannel, channel_id: channel}
    post = %{message.(pts) | peer_id: peer}
    update = %{_: :updateNewChannelMessage, message: post, pts: pts, pts_count: 1}
    chat = Telixir.TL.Defaults.object(:channel, id: channel, access_hash: channel * 7, title: "channel")

    %{_: :updates, updates: [update], users: [], chats: [chat], date: 0, seq: 0}
    |> Telixir.TL.Api.encode()
    |> IO.iodata_to_binary()
  end

run_channels = fn bodies ->
  peers = Peers.new()

  sync =
    Enum.reduce(bodies, Sync.new(start, 42), fn body, sync ->
      {:ok, object} = Telixir.TL.Api.decode(body)
      :ok = Peers.store(peers, object)
      {_deliveries, next, _actions} = Sync.handle(sync, object)
      next
    end)

  :ets.delete(peers.rows)
  :ets.delete(peers.dirty)

  # The engine handles the cache's first-change notice; here it would pile up in the mailbox.
  receive do
    :peers_changed -> :ok
  after
    0 -> :ok
  end

  sync
end

run = fn bodies ->
  Enum.reduce(bodies, Sync.new(start, 42), fn body, sync ->
    {:ok, object} = Telixir.TL.Api.decode(body)
    {_deliveries, next, _actions} = Sync.handle(sync, object)
    next
  end)
end

# Both runs must end with every update applied.
for input <- [bodies, shuffled], do: %{pts: ^n} = Sync.saved(run.(input))
%{channels: positions} = Sync.saved(run_channels.(channel_bodies))
true = map_size(positions) == channels and Enum.all?(positions, fn {_id, pts} -> pts == 10 end)

Benchee.run(
  %{
    "decode + order 1,000 updates, in order" => fn -> run.(bodies) end,
    "decode + order 1,000 updates, shuffled in windows of 8" => fn -> run.(shuffled) end,
    "decode only, 1,000 updates" => fn -> Enum.each(bodies, &Telixir.TL.Api.decode/1) end,
    "decode + cache peers + order 1,000 channel posts, 100 channels" => fn ->
      run_channels.(channel_bodies)
    end,
    "decode only, 1,000 channel posts" => fn -> Enum.each(channel_bodies, &Telixir.TL.Api.decode/1) end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
