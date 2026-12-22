# Which :crypto calls stop scaling with parallel processes, call by call.
#
#     mix run bench/crypto_contention.exs [--seconds 2] [--output path.json]
#
# Follow-up to parallel_scaling.exs: isolates crypto_update on an existing ECB state, a
# single ECB call over 1 KiB, and two ways to compute SHA-256 (:crypto.hash/2, or
# hash_update/hash_final from a digest state made once per process). Also: crypto_init alone,
# strong_rand_bytes as the message padding used it, and a fresh 1 KiB binary with no crypto
# at all (binary allocator carriers: on Windows ERTS has no mseg_alloc, see bench/RESULTS.md).
{opts, [], []} = OptionParser.parse(System.argv(), strict: [seconds: :integer, output: :string])
seconds = Keyword.get(opts, :seconds, 2)
schedulers = :erlang.system_info(:schedulers_online)
counts = Enum.filter([1, 2, 4, 8, 16, 24], &(&1 <= schedulers))
key = :crypto.strong_rand_bytes(32)
block = :crypto.strong_rand_bytes(16)
kib = :crypto.strong_rand_bytes(1024)

# Each part is {per-process setup, operation}; setup runs once in the worker process.
parts = %{
  "crypto_update 16 B on one ECB state (x66)" =>
    {fn -> :crypto.crypto_init(:aes_256_ecb, key, true) end,
     fn state -> for _index <- 1..66, do: :crypto.crypto_update(state, block) end},
  "crypto_one_time ECB over 1 KiB (x1)" =>
    {fn -> nil end, fn _state -> :crypto.crypto_one_time(:aes_256_ecb, key, kib, true) end},
  "sha256 1 KiB via :crypto.hash/2 (x3)" =>
    {fn -> nil end, fn _state -> for _index <- 1..3, do: :crypto.hash(:sha256, kib) end},
  "sha256 1 KiB via hash_update/final from a cached state (x3)" =>
    {fn -> :crypto.hash_init(:sha256) end,
     fn state ->
       for _index <- 1..3, do: state |> :crypto.hash_update(kib) |> :crypto.hash_final()
     end},
  "crypto_init ECB (x1)" =>
    {fn -> nil end, fn _state -> :crypto.crypto_init(:aes_256_ecb, key, false) end},
  "strong_rand_bytes 16 B (x1)" =>
    {fn -> nil end, fn _state -> :crypto.strong_rand_bytes(16) end},
  "fresh 1 KiB binary, :binary.copy (x1)" => {fn -> nil end, fn _state -> :binary.copy(kib) end}
}

run = fn {setup, op}, n ->
  parent = self()
  deadline = System.monotonic_time(:microsecond) + seconds * 1_000_000

  pids =
    for _index <- 1..n do
      spawn_link(fn ->
        state = setup.()

        loop = fn loop, count ->
          if System.monotonic_time(:microsecond) < deadline do
            op.(state)
            loop.(loop, count + 1)
          else
            count
          end
        end

        send(parent, {:done, self(), loop.(loop, 0)})
      end)
    end

  Enum.sum(for pid <- pids, do: receive(do: ({:done, ^pid, count} -> count))) / seconds
end

report =
  for {name, part} <- parts, into: %{} do
    single = run.(part, 1)

    rows =
      for n <- counts do
        rate = if n == 1, do: single, else: run.(part, n)
        %{processes: n, ops_per_second: rate, speedup: rate / single}
      end

    IO.puts("\n#{name}")

    for row <- rows,
        do:
          IO.puts(
            "  #{row.processes} procs: #{round(row.ops_per_second)} ops/s, speedup #{Float.round(row.speedup, 1)}x"
          )

    {name, rows}
  end

if path = opts[:output] do
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, JSON.encode!(%{schedulers: schedulers, seconds: seconds, parts: report}))
end
