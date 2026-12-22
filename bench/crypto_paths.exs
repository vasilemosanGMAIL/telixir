# The crypto of every message, at the sizes that matter: 1 KiB (a request or a small answer),
# 64 KiB, and 512 KiB (an upload part). AES-256-IGE alone, then whole messages
# (EncryptedMessage: msg_key, keys, IGE, checks).
#
#     mix run bench/crypto_paths.exs

alias Telixir.MTProto.Crypto.IGE
alias Telixir.MTProto.EncryptedMessage

key = :crypto.strong_rand_bytes(32)
iv = :crypto.strong_rand_bytes(32)
auth_key = 256 |> :crypto.strong_rand_bytes() |> Telixir.MTProto.AuthKey.new()
header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}

sizes = [{"1 KiB", 1024}, {"64 KiB", 64 * 1024}, {"512 KiB", 512 * 1024}]

jobs =
  Enum.flat_map(sizes, fn {label, size} ->
    data = :crypto.strong_rand_bytes(size)
    encrypted = data |> IGE.encrypt(key, iv) |> IO.iodata_to_binary()
    body = :crypto.strong_rand_bytes(size)

    packet =
      auth_key |> EncryptedMessage.encrypt(header, body, :server) |> IO.iodata_to_binary()

    [
      {"IGE encrypt #{label}", fn -> IGE.encrypt(data, key, iv) end},
      {"IGE decrypt #{label}", fn -> IGE.decrypt(encrypted, key, iv) end},
      {"message encrypt #{label}", fn -> EncryptedMessage.encrypt(auth_key, header, body, :client) end},
      {"message decrypt #{label}", fn -> EncryptedMessage.decrypt(auth_key, packet, :server) end}
    ]
  end)

Benchee.run(Map.new(jobs),
  time: 2,
  memory_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
