# MTProto crypto baseline: AES-256-IGE, whole messages (every request and answer), and the
# auth key exchange pieces.
#
#     mix run bench/mtproto_crypto.exs

alias Telixir.MTProto.Crypto.IGE
alias Telixir.MTProto.Crypto.PQ
alias Telixir.MTProto.Crypto.RSA

key = :crypto.strong_rand_bytes(32)
iv = :crypto.strong_rand_bytes(32)
small = :crypto.strong_rand_bytes(1024)
large = :crypto.strong_rand_bytes(64 * 1024)
large_encrypted = IGE.encrypt(large, key, iv)
[_production, test_key] = RSA.keys()
inner = :crypto.strong_rand_bytes(144)

auth_key = 256 |> :crypto.strong_rand_bytes() |> Telixir.MTProto.AuthKey.new()
header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}
body = :crypto.strong_rand_bytes(1024)

packet =
  auth_key |> Telixir.MTProto.EncryptedMessage.encrypt(header, body, :server) |> IO.iodata_to_binary()

Benchee.run(
  %{
    "IGE encrypt 1 KB" => fn -> IGE.encrypt(small, key, iv) end,
    "IGE encrypt 64 KB" => fn -> IGE.encrypt(large, key, iv) end,
    "IGE decrypt 64 KB" => fn -> IGE.decrypt(large_encrypted, key, iv) end,
    "encrypt message, 1 KB body" => fn ->
      Telixir.MTProto.EncryptedMessage.encrypt(auth_key, header, body, :client)
    end,
    "decrypt + check message, 1 KB body" => fn ->
      Telixir.MTProto.EncryptedMessage.decrypt(auth_key, packet, :server)
    end,
    "RSA_PAD 144 bytes" => fn -> RSA.encrypt_pad(inner, test_key) end,
    "factorise 64-bit pq" => fn -> {:ok, _pq} = PQ.factorize(0x17ED48941A08F981) end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
