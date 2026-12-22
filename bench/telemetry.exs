# What the [:telixir, :request, ...] span (Telixir.Client.Telemetry.span/2, Telixir.Telemetry) adds to each
# call: the call itself is a function returning at once, so all that's measured is the span,
# with no handler attached (most users) and with one cheap handler (a metrics reporter).
#
#     mix run bench/telemetry.exs
#
# Compare with a loopback round trip of about 100 to 200 us (bench/RESULTS.md, healthy_single).

meta = %{client: :bench, dc: 2, method: :"help.getConfig"}
result = {:ok, %{_: :config}}
call = fn -> result end

attach = fn ->
  handler = fn _event, _measurements, _meta, counter -> :counters.add(counter, 1, 1) end
  counter = :counters.new(1, [])
  events = [[:telixir, :request, :start], [:telixir, :request, :stop]]
  :ok = :telemetry.attach_many("bench", events, handler, counter)
end

Benchee.run(
  %{
    "bare call" => fn -> call.() end,
    "span, no handler" => fn -> Telixir.Client.Telemetry.span(meta, call) end
  },
  time: 5,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)

:ok = attach.()

Benchee.run(
  %{"span, one handler" => fn -> Telixir.Client.Telemetry.span(meta, call) end},
  time: 5,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)

:telemetry.detach("bench")
