# Saving a changed peer with Telixir.Storage.File, whose peers file is read, merged and written
# again each time (at most every 30 s per account), and the part of it that opens the file
# (Telixir.Client.Sealed): decrypting and decoding.
#
#     mix run bench/storage_peers.exs
dir = Path.join(System.tmp_dir!(), "telixir_bench_peers_#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)
key = :crypto.strong_rand_bytes(32)

inputs =
  for count <- [1_000, 10_000, 50_000], into: %{} do
    peers =
      for id <- 1..count do
        %Telixir.Storage.Peer{
          type: :user,
          id: id,
          access_hash: id * 7_919_000_003,
          usernames: ["user_#{id}"],
          phone: "4070#{id}"
        }
      end

    {:ok, storage} =
      Telixir.Storage.File.init(path: Path.join(dir, "#{count}.session"), key: key)

    :ok = Telixir.Storage.File.put_peers(storage, peers)

    sealed =
      peers
      |> Map.new(&{{&1.type, &1.id}, &1})
      |> Telixir.Client.Sealed.seal(key, "bench")
      |> IO.iodata_to_binary()

    {"#{count} peers", %{storage: storage, changed: [hd(peers)], sealed: sealed}}
  end

Benchee.run(
  %{
    "put_peers/2, one changed" => fn input ->
      :ok = Telixir.Storage.File.put_peers(input.storage, input.changed)
    end,
    "Sealed.open/3" => fn input ->
      {:ok, _peers} = Telixir.Client.Sealed.open(input.sealed, key, "bench")
    end
  },
  inputs: inputs,
  time: 3,
  memory_time: 1,
  warmup: 1,
  print: [configuration: false, fast_warning: false]
)

File.rm_rf!(dir)
