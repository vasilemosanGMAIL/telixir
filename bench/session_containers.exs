# Handling a container of small updates in Telixir.MTProto.Session.Inbox.handle/2: classify,
# ack and check the id of each inner message. 100 containers of 10 updates per run.
# Run: mix run bench/session_containers.exs
alias Telixir.MTProto.Service
alias Telixir.MTProto.Session.Data
alias Telixir.MTProto.Session.Inbox

session = %{%Data{} | session_id: <<1::64>>}
update = <<0xE317AF7E::little-32>>
base = 7_650_000_000_000_000_001

containers =
  for outer <- 1..100 do
    first = base + outer * 400
    inner = for n <- 0..9, do: %{msg_id: first + n * 4, seq_no: 1, body: update}
    body = inner |> Service.container() |> IO.iodata_to_binary()
    %{salt: <<0::64>>, session_id: <<1::64>>, msg_id: first + 100, seq_no: 0, body: body}
  end

Benchee.run(
  %{
    "100 containers of 10 updates" => fn ->
      Enum.reduce(containers, session, fn message, acc -> elem(Inbox.handle(acc, message), 0) end)
    end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
