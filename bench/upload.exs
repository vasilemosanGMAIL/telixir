# Uploading files (Telixir.Client.Upload): 512 KB parts saved on the home DC's media session, 1, 4
# or 8 at a time, through the whole real path (TL encoding, AES-IGE, TCP framing) to the
# local fake server, which decrypts and acknowledges each part.
#
#     mix run bench/upload.exs
#
# No network: loopback only, so this measures the client's own cost per byte and how well
# parallel parts overlap encryption with the round trips. Telegram's real round trips (tens of
# ms) make parallel parts matter more than here.
mtproto_support = Path.expand("../apps/telixir_mtproto/test/support", __DIR__)
telixir_support = Path.expand("../apps/telixir/test/support", __DIR__)
Code.require_file("fake_server.exs", mtproto_support)
Code.require_file("fake_dc.exs", mtproto_support)
Code.require_file("tl_defaults.exs", telixir_support)
Code.require_file("fake_telegram.exs", telixir_support)
Code.require_file("fake_media.exs", telixir_support)
Code.require_file("fake_files.exs", telixir_support)
Code.require_file("fake_history.exs", telixir_support)
Code.require_file("fake_actions.exs", telixir_support)

phone = "+99966 2 1234"
fake = FakeTelegram.start(accounts: %{phone => %{id: 42, password: nil}})

{:ok, _client} =
  Telixir.start_link(
    name: :bench_upload,
    api_id: 1,
    api_hash: "bench-hash",
    test: true,
    dc: {2, {127, 0, 0, 1}, fake.port},
    rsa_keys: [Telixir.MTProto.FakeServer.rsa().public]
  )

{:ok, _user} = Telixir.login(:bench_upload, phone: phone, code: "22222")

dir = Path.join(System.tmp_dir!(), "telixir_bench_upload")
File.mkdir_p!(dir)
path = Path.join(dir, "20mb.bin")
File.write!(path, :crypto.strong_rand_bytes(20 * 1024 * 1024))
small = {:binary, :crypto.strong_rand_bytes(5 * 1024 * 1024), "5mb.bin"}
# Chunks of another size than the parts (as from S3 or an HTTP body), cut into parts on the way.
stream = {:stream, File.stream!(path, 64 * 1024), "20mb.bin", 20 * 1024 * 1024}

upload = fn file, parallel ->
  {:ok, _uploaded} = Telixir.Client.Upload.upload(:bench_upload, file, parallel: parallel)
end

Benchee.run(
  %{
    "5 MB from memory, 1 part at a time" => fn -> upload.(small, 1) end,
    "5 MB from memory, 4 parts at a time" => fn -> upload.(small, 4) end,
    "20 MB from disk, 1 part at a time" => fn -> upload.(path, 1) end,
    "20 MB from disk, 4 parts at a time" => fn -> upload.(path, 4) end,
    "20 MB from disk, 8 parts at a time" => fn -> upload.(path, 8) end,
    "20 MB from a stream of 64 KB chunks, 4 parts at a time" => fn -> upload.(stream, 4) end
  },
  time: 10,
  warmup: 2,
  memory_time: 2,
  print: [fast_warning: false]
)

# The account's other requests while uploads run: parts go on the home DC's media
# session, so a request on the main session doesn't queue behind 512 KB parts.
latencies = fn n ->
  for _i <- 1..n do
    {time, {:ok, _dc}} =
      :timer.tc(fn -> Telixir.invoke(:bench_upload, %{_: :"help.getNearestDc"}) end)

    time
  end
end

percentiles = fn times ->
  sorted = Enum.sort(times)
  at = fn p -> Enum.at(sorted, min(length(sorted) - 1, trunc(length(sorted) * p))) end
  "p50 #{at.(0.5)} us, p99 #{at.(0.99)} us"
end

IO.puts("help.getNearestDc, idle: " <> percentiles.(latencies.(500)))

uploading =
  Task.async(fn ->
    for _i <- 1..5, do: upload.(path, 4)
  end)

IO.puts("help.getNearestDc, during 20 MB uploads: " <> percentiles.(latencies.(500)))
Task.await(uploading, :infinity)

File.rm_rf!(dir)
