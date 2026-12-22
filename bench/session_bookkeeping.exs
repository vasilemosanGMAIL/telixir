# Local request lifecycle overhead, acknowledgements, transport framing and the check for
# server message ids already handled (Telixir.MTProto.Session.Seen), alone and inside Inbox.handle/2.
# Run: mix run bench/session_bookkeeping.exs
# The legacy comparator reproduces the former map insert/pop only; it provided no
# deadlines, caller monitoring or capacity limit. No network or encryption is measured.
# Tiny operations are batched 1000 times to avoid measuring individual clock ticks.
# Divide their latency, allocation and reductions by 1000 for per-operation estimates.
defmodule Bench.RequestBaseline do
  @moduledoc false

  @doc false
  @spec take(Telixir.MTProto.Session.Data.t(), integer()) :: {map() | nil, Telixir.MTProto.Session.Data.t()}
  def take(data, msg_id) do
    {request, next} = Telixir.MTProto.Session.Data.pop(data, msg_id)
    {request, if(request, do: Telixir.MTProto.Session.Data.release(next, request), else: next)}
  end
end

alias Telixir.MTProto.Session.Data
alias Telixir.MTProto.Session.Inbox
alias Telixir.MTProto.Session.Pending
alias Telixir.MTProto.Session.Seen
alias Telixir.MTProto.Transport.Intermediate

body = :binary.copy(<<1>>, 1024)
from = {self(), make_ref()}
legacy_request = %{from: from, body: body, kind: :rpc}
packet = body |> Intermediate.frame() |> IO.iodata_to_binary()
data = %Data{}
batch = fn operation -> fn -> Enum.each(1..1000, fn _index -> operation.() end) end end

# Server ids are odd and mostly increasing; a full window of 256 is the steady state.
ids = Enum.map(1..1000, &(&1 * 4 + 1_000_001))
shuffled = ids |> Enum.chunk_every(8) |> Enum.flat_map(&Enum.shuffle/1)
full = Enum.reduce(1..256, nil, fn id, acc -> elem(Seen.check(acc, id * 4 + 1), 1) end)
seen_all = fn list -> Enum.reduce(list, full, fn id, acc -> elem(Seen.check(acc, id), 1) end) end

# A small update (updatesTooLong), as the session hands one to Inbox.handle/2.
session = %{data | session_id: <<1::64>>, seen: full}
update = <<0xE317AF7E::little-32>>

messages =
  Enum.map(ids, &%{salt: <<0::64>>, session_id: <<1::64>>, msg_id: &1, seq_no: 1, body: update})

inbox = fn ->
  Enum.reduce(messages, session, fn message, acc -> elem(Inbox.handle(acc, message), 0) end)
end

Benchee.run(
  %{
    "legacy request map insert/pop, 1000 ops" =>
      batch.(fn ->
        tracked = %{data | pending: Map.put(data.pending, 4, legacy_request)}
        {request, pending} = Map.pop(tracked.pending, 4)
        {request, %{tracked | pending: pending}}
      end),
    "bounded request former completion, 1000 ops" =>
      batch.(fn ->
        {:ok, admitted, request} = Pending.admit(data, from, body, :rpc, Pending.deadline(30_000))
        admitted |> Data.track(4, request) |> Bench.RequestBaseline.take(4)
      end),
    "bounded request admit/complete, 1000 ops" =>
      batch.(fn ->
        {:ok, admitted, request} = Pending.admit(data, from, body, :rpc, Pending.deadline(30_000))
        admitted |> Data.track(4, request) |> Data.take(4)
      end),
    "ack accumulate/flush 1024" => fn ->
      queued = Enum.reduce(1..1024, data, &Data.queue_ack(&2, &1))
      Data.take_acks(queued)
    end,
    "transport split 1 KB, 1000 ops" => batch.(fn -> Intermediate.split(packet) end),
    "seen ids check, 1000 increasing ids" => fn -> seen_all.(ids) end,
    "seen ids check, 1000 ids shuffled by 8" => fn -> seen_all.(shuffled) end,
    "inbox update message, 1000 ops" => inbox
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
