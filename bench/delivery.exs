# What delivering one batch of updates costs the updates engine, per subscriber, with the
# users and chats Telegram sends alongside:
#
#     mix run bench/delivery.exs
#
# A batch is 100 new messages in 100 chats, with 100 users and 100 chats (about 110 KB as
# terms), the shape of a busy bot's getDifference or a large container. "whole entities" sends
# every update with the batch's whole entities, as delivery did before; "trimmed" is
# Telixir.Client.Subscribers.deliver/2 now, which cuts each update's down to what it names
# (Telixir.Client.Updates.Entities). The copy happens in send/2, so it's timed in the engine.
# "one message per batch" sends the same trimmed updates as one list.
#
# Then the memory a Telixir.Handler's workers hold after the same batch: right after it, and once
# they've settled and hibernated.
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)

alias Telixir.Client.Subscribers

users =
  for id <- 1..100,
      do: Telixir.TL.Defaults.object(:user, id: id, access_hash: id * 7, first_name: "User #{id}")

chats =
  for id <- 1..100,
      do: Telixir.TL.Defaults.object(:channel, id: 1_000 + id, access_hash: id, title: "Chat #{id}")

entities = %{users: users, chats: chats}

batch =
  for i <- 1..100 do
    peer = %{_: :peerChannel, channel_id: 1_000 + i}
    from = %{_: :peerUser, user_id: i}
    text = String.duplicate("x", 100)
    message = Telixir.TL.Defaults.object(:message, id: i, peer_id: peer, from_id: from, message: text)
    {%{_: :updateNewChannelMessage, message: message, pts: i, pts_count: 1}, entities}
  end

IO.puts("entities: #{:erts_debug.flat_size(entities) * 8} bytes as terms")

drain = fn drain ->
  receive do
    {:telixir_updates, _name, updates} ->
      Enum.each(updates, fn _update -> :ok end)
      drain.(drain)

    _update ->
      drain.(drain)
  end
end

subscriber = spawn_link(fn -> drain.(drain) end)

whole = fn shared ->
  for {update, entities} <- shared, do: send(subscriber, {:telixir_update, :bench, update, entities})
end

# Benchee runs each scenario in a process of its own, and copying the batch there breaks the
# sharing: every update would get its own copy of the entities. In the engine, a batch's
# updates share one entities term; this rebuilds that before each run.
share = fn _input ->
  [{_update, entities} | _rest] = batch
  Enum.map(batch, fn {update, _copy} -> {update, entities} end)
end

_trimmed_subscriber =
  spawn_link(fn ->
    :ok = Subscribers.subscribe(:bench_delivery)
    drain.(drain)
  end)

Process.sleep(100)

Benchee.run(
  %{
    "100 updates, whole entities, 1 subscriber" => whole,
    "100 updates, trimmed, 1 subscriber" => &Subscribers.deliver(:bench_delivery, &1),
    "trim alone" => &Telixir.Client.Updates.Entities.trim/1,
    "100 updates, trimmed, one message per batch" => fn shared ->
      send(subscriber, {:telixir_updates, :bench, Telixir.Client.Updates.Entities.trim(shared)})
    end
  },
  before_each: share,
  time: 5,
  memory_time: 1,
  formatters: [{Benchee.Formatters.Console, extended_statistics: true}]
)

defmodule Bench.Quiet do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{}, _state), do: :ok
end

{:ok, handler} = Bench.Quiet.start_link(client: :bench_workers)
Process.sleep(100)
Subscribers.deliver(:bench_workers, batch)
Process.sleep(200)

workers = fn ->
  for {_id, pid, _type, _modules} <-
        handler
        |> :sys.get_state()
        |> Map.fetch!(:workers)
        |> DynamicSupervisor.which_children(),
      do: pid
end

memory = fn pids ->
  pids
  |> Enum.map(&elem(Process.info(&1, :memory), 1))
  |> Enum.sum()
end

pids = workers.()
IO.puts("#{length(pids)} workers right after the batch: #{memory.(pids)} bytes")
Process.sleep(1_500)
IO.puts("#{length(pids)} workers once settled (1 s, hibernated): #{memory.(pids)} bytes")
