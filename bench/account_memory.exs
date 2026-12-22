# Memory of idle accounts and of idle chats.
#
#     mix run bench/account_memory.exs --accounts 1000 [--output file.json]
#     mix run bench/account_memory.exs --chats 1000 [--output file.json]
#
# --accounts N starts N accounts against the loopback fake server of bench/e2e_load.exs
# (cached synthetic keys, no Telegram credentials), each connected with its client, updates
# engine, session and socket, then leaves them idle. It reports, by process kind, the count,
# how many are hibernated and the memory of the account processes (the fake server's are left
# out), at three moments counted from the last account's connection:
#
# - connected: half a second in, after a whole-VM GC;
# - idle: 45 s in, without a forced GC, so what the processes hold is what they really keep:
#   the client, engine and session hibernate after 15 s without messages;
# - after_ping: 62 s in, just after each session's keepalive ping (every 60 s) and its first
#   get_future_salts, before it hibernates again. A real idle account spends a quarter of each
#   minute like this and the rest like `idle`.
#
# It also reports the sockets on each side, and the VM's process, binary, ETS and total memory
# against a baseline taken before the server started (the fake server's own processes and
# sockets are in those deltas), and the time to start the accounts. Run one count per VM:
# memory the VM keeps after accounts stop would distort a second count.
#
# --chats N measures what an account keeps per chat it hears from, with no network:
#
# - the updates engine's sequence state (Telixir.Client.Updates.Sync) with N channels followed;
# - the peer cache (Telixir.Client.Peers, ETS) with N users and N channels;
# - a Telixir.Handler that has seen one update in each of N chats: its router and one worker per
#   chat, once the workers hibernated (a second after their last update), and the router
#   once it hibernated too (15 s without messages).
Code.require_file("../apps/telixir/test/support/tl_defaults.exs", __DIR__)
Code.require_file("support/load_metrics.exs", __DIR__)
Code.require_file("support/load_server.exs", __DIR__)
Code.require_file("support/load_runner.exs", __DIR__)

defmodule Bench.AccountMemory do
  @moduledoc false

  alias Bench.LoadRunner, as: Runner
  alias Bench.LoadServer, as: Server

  def accounts(count) do
    gc_all()
    before_pids = MapSet.new(Process.list())
    baseline = vm()

    server = Server.start(1024)
    started = System.monotonic_time(:millisecond)
    accounts = start_accounts(server, count)
    start_ms = System.monotonic_time(:millisecond) - started

    Process.sleep(500)
    gc_all()
    connected = snapshot(before_pids, server, baseline, count)
    Process.sleep(44_500)
    idle = snapshot(before_pids, server, baseline, count)
    Process.sleep(17_000)
    after_ping = snapshot(before_pids, server, baseline, count)

    Runner.stop_accounts(accounts)
    Server.stop(server)

    %{
      accounts: count,
      start_ms: start_ms,
      connected: connected,
      idle: idle,
      after_ping: after_ping
    }
  end

  # Started in batches of 100 at once, so thousands of accounts connect in a few seconds.
  defp start_accounts(server, count) do
    1..count
    |> Enum.chunk_every(100)
    |> Enum.flat_map(fn batch ->
      batch
      |> Enum.map(fn _index -> Task.async(fn -> start_owned(server) end) end)
      |> Enum.map(&Task.await(&1, 60_000))
    end)
  end

  # Runner.start_accounts/3 links the account to its caller: start it from a process that
  # stays alive, then hand the links over.
  defp start_owned(server) do
    [account] = Runner.start_accounts(server, 1, 64)
    owner = Process.whereis(:account_memory_owner)
    send(owner, {:adopt, account})
    Process.unlink(account.account)
    Process.unlink(account.storage)
    account
  end

  defp snapshot(before_pids, server, baseline, count) do
    server_pids = MapSet.new([server.acceptor | Server.handlers(server)])

    pids =
      Process.list()
      |> Enum.reject(&(MapSet.member?(before_pids, &1) or MapSet.member?(server_pids, &1)))
      |> Enum.reject(&(&1 == self()))

    kinds =
      pids
      |> Enum.map(fn pid ->
        {kind(pid), info(pid, :memory), binary_bytes(pid), hibernated?(pid)}
      end)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {kind, rows} -> kind_row(kind, rows, count) end)
      |> Enum.sort_by(& &1.bytes, :desc)

    now = vm()
    process_bytes = kinds |> Enum.map(& &1.bytes) |> Enum.sum()
    pid_set = MapSet.new(pids)

    %{
      kinds: kinds,
      account_processes: length(pids),
      account_process_bytes: process_bytes,
      account_process_bytes_per_account: div(process_bytes, count),
      account_ets: ets(pid_set, count),
      account_ports: ports(&MapSet.member?(pid_set, &1), count),
      server_ports: ports(&MapSet.member?(server_pids, &1), count),
      server_process_bytes_per_account:
        div(server_pids |> Enum.map(&info(&1, :memory)) |> Enum.sum(), count),
      vm_delta: Map.new(now, fn {key, value} -> {key, value - Map.fetch!(baseline, key)} end),
      vm_delta_per_account:
        Map.new(now, fn {key, value} -> {key, div(value - Map.fetch!(baseline, key), count)} end)
    }
  end

  defp kind_row(kind, rows, count) do
    memory = rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    binary = rows |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    %{
      kind: kind,
      processes: length(rows),
      hibernated: Enum.count(rows, &elem(&1, 3)),
      bytes: memory,
      bytes_per_account: div(memory, count),
      binary_bytes_per_account: div(binary, count)
    }
  end

  # ETS tables owned by account processes, by name: count and bytes per account.
  defp ets(pid_set, count) do
    word = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.map(fn table -> {:ets.info(table, :owner), :ets.info(table, :name), table} end)
    |> Enum.filter(fn {owner, _name, _table} -> MapSet.member?(pid_set, owner) end)
    |> Enum.group_by(fn {_owner, name, _table} -> inspect(name) end, &elem(&1, 2))
    |> Map.new(fn {name, tables} ->
      words = tables |> Enum.map(&(:ets.info(&1, :memory) || 0)) |> Enum.sum()
      {name, %{tables: length(tables), bytes_per_account: div(words * word, count)}}
    end)
  end

  # Sockets owned by the given processes: their count, the port memory the VM reports, and
  # the user-space buffer size each one is configured with.
  defp ports(owned?, count) do
    ports = Enum.filter(Port.list(), &owned?.(port_info(&1, :connected)))
    buffers = Enum.map(ports, &buffer/1)

    %{
      count: length(ports),
      bytes_per_account: div(ports |> Enum.map(&port_info(&1, :memory)) |> Enum.sum(), count),
      buffer_bytes: Enum.max([0 | buffers])
    }
  end

  defp port_info(port, key) do
    case Port.info(port, key) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp buffer(port) do
    case :inet.getopts(port, [:buffer]) do
      {:ok, [buffer: bytes]} -> bytes
      _other -> 0
    end
  end

  # OTP 29 shows a hibernated gen_server or gen_statem in loop_hibernate.
  defp hibernated?(pid) do
    case info(pid, :current_function) do
      {_module, function, _arity} -> function in [:hibernate, :loop_hibernate]
      _other -> false
    end
  end

  defp vm do
    memory = :erlang.memory()

    %{
      total: memory[:total],
      processes: memory[:processes],
      binary: memory[:binary],
      ets: memory[:ets],
      ports: :erlang.system_info(:port_count),
      process_count: :erlang.system_info(:process_count)
    }
  end

  defp kind(pid) do
    case :proc_lib.translate_initial_call(pid) do
      {module, _fun, _arity} -> inspect(module)
      _other -> "unknown"
    end
  end

  defp info(pid, key) do
    case Process.info(pid, key) do
      {^key, value} -> value
      nil -> 0
    end
  end

  defp binary_bytes(pid) do
    case Process.info(pid, :binary) do
      {:binary, binaries} ->
        binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      nil ->
        0
    end
  end

  defp gc_all, do: Enum.each(Process.list(), &:erlang.garbage_collect/1)

  # --- chats ------------------------------------------------------------------------------------

  def chats(count) do
    %{
      chats: count,
      sync_bytes_per_channel: sync_per_channel(count),
      peers_bytes_per_user_and_channel: peers_per_chat(count),
      handler: handler_per_chat(count)
    }
  end

  defp sync_per_channel(count) do
    start = %{pts: 0, qts: 0, seq: 0, date: 0}
    empty = Telixir.Client.Updates.Sync.new(start, 42)

    full =
      Enum.reduce(1..count, empty, fn channel, sync ->
        update = %{
          _: :updateNewChannelMessage,
          message: message(%{_: :peerChannel, channel_id: channel}, 1),
          pts: 1,
          pts_count: 1
        }

        chat = Telixir.TL.Defaults.object(:channel, id: channel, access_hash: channel * 7, title: "c")
        object = %{_: :updates, updates: [update], users: [], chats: [chat], date: 0, seq: 0}
        {_deliveries, next, _actions} = Telixir.Client.Updates.Sync.handle(sync, object)
        next
      end)

    div(words(full) - words(empty), count)
  end

  defp peers_per_chat(count) do
    peers = Telixir.Client.Peers.new()
    empty = :ets.info(peers.rows, :memory) + :ets.info(peers.dirty, :memory)

    users =
      for id <- 1..count do
        Telixir.TL.Defaults.object(:user,
          id: id,
          access_hash: id * 3,
          first_name: "Ana",
          username: "user#{id}"
        )
      end

    chats =
      for id <- 1..count do
        Telixir.TL.Defaults.object(:channel, id: id, access_hash: id * 7, title: "channel #{id}")
      end

    :ok = Telixir.Client.Peers.store(peers, %{users: users, chats: chats})
    full = :ets.info(peers.rows, :memory) + :ets.info(peers.dirty, :memory)
    word = :erlang.system_info(:wordsize)

    receive do
      :peers_changed -> :ok
    after
      0 -> :ok
    end

    :ets.delete(peers.rows)
    :ets.delete(peers.dirty)
    div((full - empty) * word, count)
  end

  defp handler_per_chat(count) do
    name = {:account_memory_chats, make_ref()}
    {:ok, handler} = Bench.MemoryHandler.start_link(client: name, arg: self())
    Process.sleep(100)
    before_pids = MapSet.new(Process.list())
    router_before = info(handler, :memory)
    user = Telixir.TL.Defaults.object(:user, id: 7, access_hash: 70, first_name: "Ana", username: "ana")

    for chat <- 1..count do
      update = %{
        _: :updateNewMessage,
        message: message(%{_: :peerUser, user_id: chat}, chat),
        pts: chat,
        pts_count: 1
      }

      Telixir.Client.Subscribers.deliver(name, [{update, %{users: [user], chats: []}}])
    end

    for _chat <- 1..count do
      receive do
        :handled -> :ok
      after
        10_000 -> raise "handler didn't see every update"
      end
    end

    # Workers hibernate a second after their last update.
    Process.sleep(1500)
    workers = Enum.reject(Process.list(), &MapSet.member?(before_pids, &1))
    worker_bytes = workers |> Enum.map(&info(&1, :memory)) |> Enum.sum()
    router_after = info(handler, :memory)
    Process.sleep(15_000)
    router_hibernated = info(handler, :memory)
    Process.unlink(handler)
    Process.exit(handler, :kill)

    %{
      workers: length(workers),
      bytes_per_worker: div(worker_bytes, max(length(workers), 1)),
      router_bytes_before: router_before,
      router_bytes_after: router_after,
      router_bytes_per_chat: div(router_after - router_before, count),
      router_bytes_hibernated: router_hibernated,
      router_bytes_per_chat_hibernated: div(router_hibernated - router_before, count)
    }
  end

  defp message(peer, id) do
    %{_: :message, id: id, peer_id: peer, date: 0, message: String.duplicate("x", 100)}
  end

  defp words(term), do: :erts_debug.size(term) * :erlang.system_info(:wordsize)
end

defmodule Bench.MemoryHandler do
  @moduledoc false
  use Telixir.Handler

  @impl Telixir.Handler
  def handle_message(%Telixir.Message{}, bench) do
    send(bench, :handled)
    :ok
  end
end

{opts, [], []} =
  OptionParser.parse(System.argv(),
    strict: [accounts: :integer, chats: :integer, output: :string]
  )

# Owns the accounts' links, so they outlive the tasks that started them.
owner =
  spawn(fn ->
    Process.flag(:trap_exit, true)

    loop = fn loop ->
      receive do
        {:adopt, account} ->
          Process.link(account.account)
          Process.link(account.storage)
          loop.(loop)

        {:EXIT, _pid, _reason} ->
          loop.(loop)
      end
    end

    loop.(loop)
  end)

Process.register(owner, :account_memory_owner)

result =
  cond do
    count = opts[:accounts] ->
      Bench.AccountMemory.accounts(count)

    count = opts[:chats] ->
      Bench.AccountMemory.chats(count)

    true ->
      raise ArgumentError, "give --accounts N or --chats N"
  end

json = JSON.encode!(result)
IO.puts(json)

if path = opts[:output] do
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, json)
end
