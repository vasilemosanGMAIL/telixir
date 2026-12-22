defmodule Telixir.MTProto.Transport.Obfuscated do
  @moduledoc """
  The obfuscation layer of MTProto's TCP transports
  ([spec](https://core.telegram.org/mtproto/mtproto-transports#transport-obfuscation)): the
  client opens with 64 random-looking bytes, and both directions are then encrypted with
  AES-256-CTR, so the stream looks like noise to a network filter. MTProxy uses the same
  layer, with the proxy's secret mixed into the keys.

  The 64 opening bytes (`init`) are random, except:

    * they must not look like another protocol: the first byte isn't `0xef` (abridged), the
      first four aren't `HEAD`, `PVrG`, `POST`, `GET `, `OPTI`, a TLS record header or another
      transport's tag, and bytes 4-7 aren't all zero
    * bytes 56-59 are the inner transport's tag (`0xeeeeeeee` intermediate, `0xdddddddd`
      padded intermediate)
    * bytes 60-61 are the DC id, signed little-endian (`+10000` for test DCs, negative for media
      DCs): an MTProxy routes by it

  The client's key and IV are bytes 8-39 and 40-55; the server's are the same 48 bytes
  reversed. With an MTProxy secret, each key is `SHA-256(key <> secret)`. What's sent is `init`
  with its last 8 bytes (the tag and DC) replaced by their encryption, and the encryption
  stream continues from there.
  """

  @typedoc "The two AES-256-CTR streams of one connection (`:crypto` states, one-way each)."
  @type streams :: %{encrypt: :crypto.crypto_state(), decrypt: :crypto.crypto_state()}

  @forbidden_starts [
    "HEAD",
    "PVrG",
    "POST",
    "GET ",
    "OPTI",
    <<0x16, 0x03, 0x01, 0x02>>,
    <<0xDD, 0xDD, 0xDD, 0xDD>>,
    <<0xEE, 0xEE, 0xEE, 0xEE>>
  ]

  @doc """
  Starts an obfuscated connection with inner transport `tag` (4 bytes) to DC `dc` (the signed
  id in the header), with an MTProxy `secret` (16 bytes) or none. Returns the 64 bytes to send
  first and the streams.
  """
  @spec start(<<_::32>>, integer(), <<_::128>> | nil) :: {<<_::512>>, streams()}
  def start(tag, dc, secret), do: start(random_init(), tag, dc, secret)

  @doc """
  Like `start/3`, from given random bytes (64 bytes that `valid_init?/1` accepts): for test
  vectors.
  """
  @spec start(<<_::512>>, <<_::32>>, integer(), <<_::128>> | nil) :: {<<_::512>>, streams()}
  def start(<<head::binary-56, _tag_and_dc::binary-6, tail::binary-2>>, tag, dc, secret) do
    init = <<head::binary, tag::binary-4, dc::little-signed-16, tail::binary>>
    <<_first::binary-8, keys::binary-48, _rest::binary-8>> = init
    <<encrypt_key::binary-32, encrypt_iv::binary-16>> = keys
    <<decrypt_key::binary-32, decrypt_iv::binary-16>> = reverse(keys)

    encrypt = stream(encrypt_key, encrypt_iv, secret)
    decrypt = stream(decrypt_key, decrypt_iv, secret)
    <<_plain::binary-56, hidden::binary-8>> = :crypto.crypto_update(encrypt, init)
    {<<head::binary, hidden::binary>>, %{encrypt: encrypt, decrypt: decrypt}}
  end

  @doc """
  Whether 64 bytes can open a connection: see the moduledoc.

      iex> Telixir.MTProto.Transport.Obfuscated.valid_init?(<<0xEF, 1::504>>)
      false
      iex> Telixir.MTProto.Transport.Obfuscated.valid_init?("POST" <> <<1::480>>)
      false
      iex> Telixir.MTProto.Transport.Obfuscated.valid_init?(<<1::32, 0::32, 1::448>>)
      false
      iex> Telixir.MTProto.Transport.Obfuscated.valid_init?(<<1::32, 1::32, 1::448>>)
      true
  """
  @spec valid_init?(<<_::512>>) :: boolean()
  def valid_init?(<<0xEF, _rest::binary>>), do: false
  def valid_init?(<<_start::binary-4, 0::32, _rest::binary>>), do: false
  def valid_init?(<<start::binary-4, _rest::binary>>), do: start not in @forbidden_starts

  defp random_init do
    init = :crypto.strong_rand_bytes(64)
    if valid_init?(init), do: init, else: random_init()
  end

  # AES-256-CTR without a MAC is what the obfuscation protocol prescribes: it only disguises
  # the stream, whose MTProto messages are encrypted and authenticated inside it.
  # sobelow_skip ["Crypto.WeakCipher"]
  defp stream(key, iv, nil), do: :crypto.crypto_init(:aes_256_ctr, key, iv, true)

  # sobelow_skip ["Crypto.WeakCipher"]
  defp stream(key, iv, secret) do
    mixed = :crypto.hash(:sha256, [key, secret])
    :crypto.crypto_init(:aes_256_ctr, mixed, iv, true)
  end

  defp reverse(bytes) do
    bytes
    |> :binary.bin_to_list()
    |> :lists.reverse()
    |> :binary.list_to_bin()
  end
end
