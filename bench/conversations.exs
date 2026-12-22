# What open conversations (Telixir.conversation/4) cost the updates engine: delivering a batch of
# updates through Telixir.Client.Subscribers with no conversation open anywhere (the common case),
# with one open in another client, and with one open in this client in another chat. Then
# Telixir.Client.Conversations.open?/1 alone, with 1,000 conversations open in other clients.
#
#     mix run bench/conversations.exs
#
# Each run delivers 100 new-message updates of 100 chats to one raw subscriber, which drains
# them. Only the engine's side is timed (the deliver call); the subscriber receives in its
# own process.
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)

alias Telixir.Client.Subscribers

batch =
  for i <- 1..100 do
    peer = %{_: :peerUser, user_id: rem(i, 100) + 1}
    message = Telixir.TL.Defaults.object(:message, id: i, peer_id: peer, message: "Still free?")
    {%{_: :updateNewMessage, message: message, pts: i, pts_count: 1}, %{users: [], chats: []}}
  end

drain = fn drain ->
  receive do
    _update -> drain.(drain)
  end
end

subscriber =
  spawn_link(fn ->
    :ok = Subscribers.subscribe(:bench_client)
    drain.(drain)
  end)

# Holds a conversation's registration (as Telixir.Client.Conversation.Server does) until told.
hold = fn {client, chat_id} ->
  bench = self()

  spawn_link(fn ->
    :ok = Telixir.Client.Conversations.register(client, chat_id, :skip)
    send(bench, :registered)

    receive do
      :stop -> :ok
    end
  end)
  |> tap(fn _pid ->
    receive do
      :registered -> :ok
    end
  end)
end

Process.sleep(100)
false = Telixir.Client.Conversations.open?(:bench_client)

run = fn -> Subscribers.deliver(:bench_client, batch) end

Benchee.run(
  %{
    "100 updates, no conversation open" => run,
    "100 updates, one open in another client" =>
      {fn _holder -> run.() end,
       before_scenario: fn _input -> hold.({:other_client, 1}) end,
       after_scenario: &send(&1, :stop)},
    "100 updates, one open in this client, other chat" =>
      {fn _holder -> run.() end,
       before_scenario: fn _input -> hold.({:bench_client, 999}) end,
       after_scenario: &send(&1, :stop)}
  },
  time: 3,
  warmup: 1,
  print: [fast_warning: false]
)

others = for i <- 1..1_000, do: hold.({{:other_client, i}, i})

Benchee.run(
  %{
    "open?/1, 1,000 open in other clients" => fn ->
      Telixir.Client.Conversations.open?(:bench_client)
    end
  },
  time: 2,
  warmup: 0.5,
  print: [configuration: false, fast_warning: false]
)

Enum.each(others, &send(&1, :stop))
_unused = subscriber
