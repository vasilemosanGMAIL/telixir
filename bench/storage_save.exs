# Saving a session with Telixir.Storage.File: save/2 (fsync before the rename) against
# save_progress/2 (no fsync), which the client uses for its periodic saves of where it left
# off in updates. Both run in the client process, which also relays every update.
#
#     mix run bench/storage_save.exs
#
# The data is a logged-in account's: two auth keys, addresses, an updates position with 50
# followed channels.
dir = Path.join(System.tmp_dir!(), "telixir_bench_storage_#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)

{:ok, storage} =
  Telixir.Storage.File.init(path: Path.join(dir, "a.session"), key: :crypto.strong_rand_bytes(32))

key = fn -> %{auth_key: :crypto.strong_rand_bytes(256), key_id: 1, server_salt: 2} end
channels = Map.new(1..50, &{&1, &1 * 10})

data = %Telixir.Storage.Data{
  dc: 2,
  user_id: 42,
  addresses: %{2 => {{149, 154, 167, 51}, 443}, 4 => {{149, 154, 167, 91}, 443}},
  auth_keys: %{2 => key.(), 4 => key.()},
  updates: %{pts: 1, qts: 0, seq: 1, date: 1, channels: channels, channel_hashes: channels}
}

Benchee.run(
  %{
    "save/2 (fsync)" => fn -> :ok = Telixir.Storage.File.save(storage, data) end,
    "save_progress/2 (no fsync)" => fn -> :ok = Telixir.Storage.File.save_progress(storage, data) end
  },
  time: 5,
  warmup: 1,
  print: [configuration: false, fast_warning: false]
)

File.rm_rf!(dir)
