# Telixir.Handler's cost per update: the router (Telixir.Client.Handler.Router) routing it to its chat's
# worker, the worker building the Telixir.Message and running the callback, next to a plain
# Telixir.subscribe/1 process that only receives the raw update.
#
#     mix run bench/handler.exs
#
# Each run delivers 10,000 new-message updates (a 100-character text, with its sender in the
# entities, as the engine delivers them) through Telixir.Client.Subscribers and waits until the last
# one of every chat is handled. One chat runs everything in order on one worker; 100 chats
# spread over 100 workers. No network or decoding: that's bench/updates_engine.exs.
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)

defmodule Bench.CountingHandler do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "last"}, bench) do
    send(bench, :chat_done)
    :ok
  end

  def handle_message(%Telixir.Message{}, _bench), do: :ok
end

# The same, with handle_delete/2: the router also remembers each message's chat (the last
# 1,000, its default :recent_messages), so deletions find their chat.
defmodule Bench.DeletionHandler do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{text: "last"}, bench) do
    send(bench, :chat_done)
    :ok
  end

  def handle_message(%Telixir.Message{}, _bench), do: :ok

  @impl Telixir.Handler
  def handle_delete(%Telixir.Deleted{}, _bench), do: :ok
end

alias Telixir.Client.Subscribers

n = 10_000
user = Telixir.TL.Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana", username: "ana")

updates = fn chats ->
  for i <- 1..n do
    chat = rem(i, chats) + 1
    text = if i > n - chats, do: "last", else: String.duplicate("x", 100)
    peer = %{_: :peerUser, user_id: chat}
    message = Telixir.TL.Defaults.object(:message, id: i, peer_id: peer, from_id: nil, message: text)
    update = %{_: :updateNewMessage, message: message, pts: i, pts_count: 1}
    {update, %{users: [user], chats: []}}
  end
end

one_chat = updates.(1)
many_chats = updates.(100)

# Benchee measures in its own process: each run registers as :bench_waiter, before
# delivering, and the handler and the raw subscriber notify that name.
run = fn client, batch, chats ->
  Process.register(self(), :bench_waiter)
  Subscribers.deliver(client, batch)

  for _chat <- 1..chats do
    receive do
      :chat_done -> :ok
    after
      30_000 -> raise "timed out"
    end
  end

  Process.unregister(:bench_waiter)
end

# A logged-in client publishes its entry with the account's id, which the router reads once.
# Without one the router finds no client, and asks again (and builds a "no client" error)
# on every update: a cost a real handler never pays. The id is no sender's or chat's.
for client <- [:bench_handler, :bench_deleting] do
  {:ok, _owner} = Registry.register(Telixir.Client.Registry, client, %{user_id: 999_999})
end

# Started once per scenario; each run delivers a whole batch and waits for it.
{:ok, _handler} = Bench.CountingHandler.start_link(client: :bench_handler, arg: :bench_waiter)

{:ok, _deleting} =
  Bench.DeletionHandler.start_link(client: :bench_deleting, arg: :bench_waiter)

bench = self()

raw =
  spawn_link(fn ->
    :ok = Subscribers.subscribe(:bench_raw)
    send(bench, :subscribed)

    Stream.repeatedly(fn ->
      receive do
        {:telixir_update, _client, %{message: %{message: "last"}}, _entities} ->
          send(:bench_waiter, :chat_done)

        {:telixir_update, _client, _update, _entities} ->
          :ok
      end
    end)
    |> Stream.run()
  end)

receive do
  :subscribed -> :ok
end

Benchee.run(
  %{
    "raw subscriber, 10,000 updates" => fn -> run.(:bench_raw, one_chat, 1) end,
    "Telixir.Handler, 10,000 updates, 1 chat" => fn -> run.(:bench_handler, one_chat, 1) end,
    "Telixir.Handler, 10,000 updates, 100 chats" => fn -> run.(:bench_handler, many_chats, 100) end,
    "Telixir.Handler with handle_delete, 10,000 updates, 100 chats" => fn ->
      run.(:bench_deleting, many_chats, 100)
    end
  },
  time: 5,
  warmup: 1,
  memory_time: 1,
  print: [fast_warning: false]
)

_unused = raw
