# Downloading files (Telixir.Client.Download): 512 KB parts from a second DC (its own session,
# auth key and imported login), 1, 4 or 8 at a time, through the whole real path (the fake
# encrypts each part, the client decrypts it with AES-IGE, decodes upload.file) into memory or
# a file.
#
#     mix run bench/download.exs
#
# No network: loopback only, so this measures the client's own cost per byte, mostly
# decryption, which runs in the session process. Telegram's real round trips (tens of ms) make
# parallel parts matter more than here.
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
account = %{phone => %{id: 42, password: nil}}
data = :crypto.strong_rand_bytes(20 * 1024 * 1024)
files = FakeTelegram.start(dc: 4, accounts: account, files: %{{:document, 77} => data})
home = FakeTelegram.start(accounts: account, other_dcs: [{4, files.port}])

{:ok, _client} =
  Telixir.start_link(
    name: :bench_download,
    api_id: 1,
    api_hash: "bench-hash",
    test: true,
    dc: {2, {127, 0, 0, 1}, home.port},
    rsa_keys: [Telixir.MTProto.FakeServer.rsa().public]
  )

{:ok, _user} = Telixir.login(:bench_download, phone: phone, code: "22222")

raw =
  Telixir.TL.Defaults.object(:document,
    id: 77,
    access_hash: 770,
    file_reference: "ref",
    dc_id: 4,
    size: byte_size(data),
    mime_type: "application/octet-stream"
  )

document = Telixir.Document.from_tl(%{_: :messageMediaDocument, document: raw})
dir = Path.join(System.tmp_dir!(), "telixir_bench_download")
File.mkdir_p!(dir)
path = Path.join(dir, "20mb.bin")

# The session and the imported login are set up once, before measuring.
{:ok, ^data} = Telixir.download_media(:bench_download, document)

download = fn to, parallel ->
  {:ok, _result} = Telixir.download_media(:bench_download, document, to: to, parallel: parallel)
end

Benchee.run(
  %{
    "20 MB to memory, 1 part at a time" => fn -> download.(:binary, 1) end,
    "20 MB to memory, 4 parts at a time" => fn -> download.(:binary, 4) end,
    "20 MB to memory, 8 parts at a time" => fn -> download.(:binary, 8) end,
    "20 MB to a file, 4 parts at a time" => fn -> download.(path, 4) end
  },
  time: 10,
  warmup: 2,
  memory_time: 2,
  print: [fast_warning: false]
)

File.rm_rf!(dir)
