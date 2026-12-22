# Our side of a like-for-like MTProto crypto comparison with Telethon (crypto_compare.py) and
# mtcute (crypto_compare.mjs). All three run the same workloads on the same fixture:
#
#   ige_encrypt_1k / ige_decrypt_1k / ige_encrypt_64k / ige_decrypt_64k   AES-256-IGE
#   sha256_1k                                                              one SHA-256 of 1 KiB
#   message_encrypt_1k   MTProto 2.0 client message with a 1 KiB body (padding, msg_key, keys, IGE)
#   message_decrypt_1k   server message with a 1 KiB body (keys, IGE, msg_key check, header)
#
# and a scaling run of message_encrypt_1k + message_decrypt_1k over 1..24 parallel workers.
#
#     mix run bench/reference/crypto_compare.exs --mode fixture --dir DIR   # writes DIR/fixture.json
#     mix run bench/reference/crypto_compare.exs --mode run --dir DIR       # writes DIR/elixir.json
#     (run crypto_compare.py and crypto_compare.mjs, see their headers)
#     mix run bench/reference/crypto_compare.exs --mode summary --dir DIR   # checks all, DIR/summary.md
#
# Options: --seconds 1.0 per repeat (3 repeats, median), --scale-seconds 2.0 per worker count.
alias Telixir.MTProto.Crypto.IGE
alias Telixir.MTProto.EncryptedMessage

{opts, [], []} =
  OptionParser.parse(System.argv(),
    strict: [mode: :string, dir: :string, seconds: :float, scale_seconds: :float]
  )

dir = Keyword.fetch!(opts, :dir)
seconds = Keyword.get(opts, :seconds, 1.0)
scale_seconds = Keyword.get(opts, :scale_seconds, 2.0)
schedulers = :erlang.system_info(:schedulers_online)
counts = Enum.uniq(Enum.filter([1, 2, 4, 8, 16, 24], &(&1 <= schedulers)))
hex = &Base.encode16(&1, case: :lower)
unhex = &Base.decode16!(&1, case: :mixed)
sha = &hex.(:crypto.hash(:sha256, &1))
fixture_path = Path.join(dir, "fixture.json")

load_fixture = fn ->
  raw = fixture_path |> File.read!() |> JSON.decode!()
  bytes = Map.new(raw["hex"], fn {name, value} -> {String.to_atom(name), unhex.(value)} end)
  Map.merge(bytes, %{msg_id: raw["msg_id"], seq_no: raw["seq_no"], expected: raw["expected"]})
end

# Runs `fun` repeatedly for `secs`, checking the clock after every call (same in all three
# scripts). Returns operations per second over the actual elapsed time.
time_loop = fn fun, secs ->
  start = System.monotonic_time(:nanosecond)
  deadline = start + round(secs * 1.0e9)

  loop = fn loop, count ->
    fun.()
    now = System.monotonic_time(:nanosecond)
    if now < deadline, do: loop.(loop, count + 1), else: {count + 1, now - start}
  end

  {count, elapsed} = loop.(loop, 0)
  count * 1.0e9 / elapsed
end

case Keyword.fetch!(opts, :mode) do
  "fixture" ->
    File.mkdir_p!(dir)
    auth_key = :crypto.strong_rand_bytes(256)
    body = :crypto.strong_rand_bytes(1024)
    pt_1k = :crypto.strong_rand_bytes(1024)
    pt_64k = :crypto.strong_rand_bytes(65_536)
    key = :crypto.strong_rand_bytes(32)
    iv = :crypto.strong_rand_bytes(32)
    salt = :crypto.strong_rand_bytes(8)
    session_id = :crypto.strong_rand_bytes(8)
    msg_id = 0x6543_2100_0000_0004
    seq_no = 1
    header = %{salt: salt, session_id: session_id, msg_id: msg_id + 1, seq_no: seq_no}

    server_packet =
      auth_key
      |> Telixir.MTProto.AuthKey.new()
      |> EncryptedMessage.encrypt(header, body, :server)
      |> IO.iodata_to_binary()

    fixture = %{
      hex: %{
        auth_key: hex.(auth_key),
        key: hex.(key),
        iv: hex.(iv),
        pt_1k: hex.(pt_1k),
        ct_1k: hex.(IGE.encrypt(pt_1k, key, iv)),
        pt_64k: hex.(pt_64k),
        ct_64k: hex.(IGE.encrypt(pt_64k, key, iv)),
        body: hex.(body),
        salt: hex.(salt),
        session_id: hex.(session_id),
        # msg_id (8, little-endian) | seq_no (4) | body length (4): what Telethon and mtcute
        # take as the message before salt and session id are prepended.
        message_prefix: hex.(<<msg_id::little-64, seq_no::little-32, 1024::little-32>>),
        server_packet: hex.(server_packet)
      },
      msg_id: msg_id,
      seq_no: seq_no,
      expected: %{
        ige_1k_sha256: sha.(IGE.encrypt(pt_1k, key, iv)),
        ige_64k_sha256: sha.(IGE.encrypt(pt_64k, key, iv)),
        body_sha256: sha.(body)
      }
    }

    File.write!(fixture_path, JSON.encode!(fixture))
    IO.puts("Fixture: #{fixture_path}")

  "run" ->
    fx = load_fixture.()
    auth_key = Telixir.MTProto.AuthKey.new(fx.auth_key)

    header = %{
      salt: fx.salt,
      session_id: fx.session_id,
      msg_id: fx.msg_id,
      seq_no: fx.seq_no
    }

    encrypt_message = fn -> EncryptedMessage.encrypt(auth_key, header, fx.body, :client) end

    decrypt_message = fn ->
      {:ok, message} = EncryptedMessage.decrypt(auth_key, fx.server_packet, :server)
      message.body
    end

    workloads = [
      {"ige_encrypt_1k", fn -> IGE.encrypt(fx.pt_1k, fx.key, fx.iv) end},
      {"ige_decrypt_1k", fn -> IGE.decrypt(fx.ct_1k, fx.key, fx.iv) end},
      {"ige_encrypt_64k", fn -> IGE.encrypt(fx.pt_64k, fx.key, fx.iv) end},
      {"ige_decrypt_64k", fn -> IGE.decrypt(fx.ct_64k, fx.key, fx.iv) end},
      {"sha256_1k", fn -> :crypto.hash(:sha256, fx.pt_1k) end},
      {"message_encrypt_1k", encrypt_message},
      {"message_decrypt_1k", decrypt_message}
    ]

    checks = %{
      ige_1k_sha256: sha.(IGE.encrypt(fx.pt_1k, fx.key, fx.iv)),
      ige_64k_sha256: sha.(IGE.encrypt(fx.pt_64k, fx.key, fx.iv)),
      decrypted_body_sha256: sha.(decrypt_message.()),
      encrypted_packet: hex.(IO.iodata_to_binary(encrypt_message.()))
    }

    single =
      for {name, fun} <- workloads, into: %{} do
        for _warm <- 1..20, do: fun.()
        rates = for _repeat <- 1..3, do: time_loop.(fun, seconds)
        median = rates |> Enum.sort() |> Enum.at(1)
        IO.puts("#{name}: #{Float.round(1.0e6 / median, 2)} us/op")
        {name, %{ops_per_second: median, us_per_op: 1.0e6 / median, repeats: rates}}
      end

    round_trip = fn ->
      encrypt_message.()
      decrypt_message.()
    end

    scaling =
      for n <- counts do
        parent = self()

        pids =
          for _index <- 1..n do
            spawn_link(fn ->
              receive do: (:go -> :ok)
              send(parent, {:rate, self(), time_loop.(round_trip, scale_seconds)})
            end)
          end

        Enum.each(pids, &send(&1, :go))
        total = Enum.sum(for pid <- pids, do: receive(do: ({:rate, ^pid, rate} -> rate)))
        IO.puts("round trip x#{n}: #{round(total)} ops/s")
        %{workers: n, ops_per_second: total}
      end

    {:ok, otp} =
      :file.read_file(
        Path.join([:code.root_dir(), "releases", System.otp_release(), "OTP_VERSION"])
      )

    report = %{
      library: "telixir (this repo)",
      backend: ":crypto (OpenSSL) per 16-byte block",
      runtime: "Elixir #{System.version()} / OTP #{String.trim(otp)}",
      crypto_lib: inspect(:crypto.info_lib()),
      schedulers: schedulers,
      checks: checks,
      single: single,
      scaling: scaling
    }

    File.write!(Path.join(dir, "elixir.json"), JSON.encode!(report))

  "summary" ->
    fx = load_fixture.()
    auth_key = Telixir.MTProto.AuthKey.new(fx.auth_key)

    reports =
      for file <- ["elixir", "telethon_cryptg", "telethon_python", "mtcute"],
          path = Path.join(dir, file <> ".json"),
          File.exists?(path),
          do: {file, path |> File.read!() |> JSON.decode!()}

    verify = fn report ->
      c = report["checks"]

      {:ok, message} =
        EncryptedMessage.decrypt(auth_key, unhex.(c["encrypted_packet"]), :client)

      %{
        ige_1k: c["ige_1k_sha256"] == fx.expected["ige_1k_sha256"],
        ige_64k: c["ige_64k_sha256"] == fx.expected["ige_64k_sha256"],
        decrypt: c["decrypted_body_sha256"] == fx.expected["body_sha256"],
        encrypt_accepted_by_ours: message.body == fx.body
      }
    end

    workloads =
      ~w(ige_encrypt_1k ige_decrypt_1k ige_encrypt_64k ige_decrypt_64k sha256_1k message_encrypt_1k message_decrypt_1k)

    fmt = fn value ->
      cond do
        value >= 1000 -> "#{round(value)}"
        value >= 10 -> :erlang.float_to_binary(value * 1.0, decimals: 1)
        true -> :erlang.float_to_binary(value * 1.0, decimals: 2)
      end
    end

    head =
      "| Workload (µs per op, lower is better) | " <>
        Enum.map_join(reports, " | ", &elem(&1, 0)) <> " |"

    sep = "|---|" <> String.duplicate("---:|", length(reports))

    rows =
      for w <- workloads do
        "| #{w} | " <>
          Enum.map_join(reports, " | ", fn {_name, r} -> fmt.(r["single"][w]["us_per_op"]) end) <>
          " |"
      end

    scale_head =
      "| Workers | " <>
        Enum.map_join(reports, " | ", &"#{elem(&1, 0)} ops/s (speed-up)") <> " |"

    scale_rows =
      for n <- counts do
        cells =
          Enum.map_join(reports, " | ", fn {_name, r} ->
            one = hd(r["scaling"])["ops_per_second"]

            case Enum.find(r["scaling"], &(&1["workers"] == n)) do
              nil -> "–"
              row -> "#{round(row["ops_per_second"])} (#{fmt.(row["ops_per_second"] / one)}×)"
            end
          end)

        "| #{n} | #{cells} |"
      end

    checks =
      for {name, r} <- reports do
        v = verify.(r)
        "- #{name}: #{r["library"]}; #{r["backend"]}; #{r["runtime"]}. Checks: #{inspect(v)}"
      end

    md =
      Enum.join(
        ["# MTProto crypto: this library vs Telethon vs mtcute", "", head, sep] ++
          rows ++
          [
            "",
            "Message encrypt + decrypt round trips, parallel workers:",
            "",
            scale_head,
            "|---|" <> String.duplicate("---:|", length(reports))
          ] ++
          scale_rows ++ ["", "Implementations and correctness checks:", ""] ++ checks,
        "\n"
      )

    File.write!(Path.join(dir, "summary.md"), md <> "\n")
    IO.puts(md)
end
