# How per-RPC work scales with parallel processes (1 to all schedulers), split into parts.
# Answers whether CPU cost per RPC grows under load because of the hardware (clock, hybrid
# cores, caches) or because of shared state such as OpenSSL locks.
#
#     mix run bench/parallel_scaling.exs [--seconds 2] [--output path.json]
#
# Each part runs the same fixed work in N processes for a fixed time and reports total
# operations per second and per-process efficiency relative to N = 1.
{opts, [], []} =
  OptionParser.parse(System.argv(), strict: [seconds: :integer, output: :string])

seconds = Keyword.get(opts, :seconds, 2)
schedulers = :erlang.system_info(:schedulers_online)
counts = Enum.uniq(Enum.filter([1, 2, 4, 8, 12, 16, 20, 24, schedulers], &(&1 <= schedulers)))

auth_key = 256 |> :crypto.strong_rand_bytes() |> Telixir.MTProto.AuthKey.new()
header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}
payload = :binary.copy("x", 1024)
request = %{_: :"help.getAppConfig", hash: 1}

result =
  Telixir.TL.Api.encode(%{_: :"help.appConfig", hash: 1, config: %{_: :jsonString, value: payload}})

body = IO.iodata_to_binary([<<0xF35C6D01::little-32, 4::little-64>>, result])

packet =
  auth_key
  |> Telixir.MTProto.EncryptedMessage.encrypt(%{header | msg_id: 5}, body, :server)
  |> IO.iodata_to_binary()

key = :crypto.strong_rand_bytes(32)
iv = :crypto.strong_rand_bytes(32)
block_1k = :crypto.strong_rand_bytes(1056)
result_bytes = IO.iodata_to_binary(result)

parts = %{
  "whole client side of one RPC" => fn ->
    _out = Telixir.MTProto.EncryptedMessage.encrypt(auth_key, header, Telixir.TL.Api.encode(request), :client)
    {:ok, message} = Telixir.MTProto.EncryptedMessage.decrypt(auth_key, packet, :server)
    <<_rpc::binary-12, bytes::binary>> = message.body
    {:ok, _value} = Telixir.TL.Api.decode_result(request, bytes)
  end,
  "IGE encrypt 1 KiB" => fn -> Telixir.MTProto.Crypto.IGE.encrypt(block_1k, key, iv) end,
  "crypto_init only (x2)" => fn ->
    _enc = :crypto.crypto_init(:aes_256_ecb, key, true)
    :crypto.crypto_init(:aes_256_ecb, key, false)
  end,
  "sha256 of 1 KiB (x3)" => fn ->
    _a = :crypto.hash(:sha256, block_1k)
    _b = :crypto.hash(:sha256, block_1k)
    :crypto.hash(:sha256, block_1k)
  end,
  "crypto.exor 16 B (x146)" => fn ->
    a = binary_part(key, 0, 16)
    b = binary_part(iv, 0, 16)
    for _index <- 1..146, do: :crypto.exor(a, b)
  end,
  "TL encode + decode result (pure Erlang)" => fn ->
    _encoded = Telixir.TL.Api.encode(request)
    {:ok, _value} = Telixir.TL.Api.decode_result(request, result_bytes)
  end
}

run = fn fun, n ->
  parent = self()
  deadline = System.monotonic_time(:microsecond) + seconds * 1_000_000

  loop = fn loop, count ->
    if System.monotonic_time(:microsecond) < deadline do
      fun.()
      loop.(loop, count + 1)
    else
      count
    end
  end

  pids =
    for _index <- 1..n, do: spawn_link(fn -> send(parent, {:done, self(), loop.(loop, 0)}) end)

  total = Enum.sum(for pid <- pids, do: receive(do: ({:done, ^pid, count} -> count)))
  total / seconds
end

report =
  for {name, fun} <- parts, into: %{} do
    for _warm <- 1..200, do: fun.()
    single = run.(fun, 1)

    rows =
      for n <- counts do
        rate = if n == 1, do: single, else: run.(fun, n)

        %{
          processes: n,
          ops_per_second: rate,
          speedup: rate / single,
          efficiency: rate / single / n
        }
      end

    IO.puts("\n#{name}")

    for row <- rows,
        do:
          IO.puts(
            "  #{row.processes} procs: #{round(row.ops_per_second)} ops/s, speedup #{Float.round(row.speedup, 1)}x, efficiency #{round(row.efficiency * 100)}%"
          )

    {name, rows}
  end

if path = opts[:output] do
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, JSON.encode!(%{schedulers: schedulers, seconds: seconds, parts: report}))
end
