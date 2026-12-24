defmodule Telixir.MTProto.Handshake.Cipher do
  @moduledoc """
  The temporary encryption of the DH step of the auth key exchange: AES-256-IGE with a key
  and IV derived from the nonces, over `SHA1(data) + data + padding`.
  """

  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.TL.MTProto

  # SHA1's.
  @hash_size 20

  @typedoc "The temporary AES key and IV."
  @type keys :: {<<_::256>>, <<_::256>>}

  @doc """
  Derives the temporary key and IV from the nonces:

      key = SHA1(new_nonce + server_nonce) + SHA1(server_nonce + new_nonce)[0, 12]
      iv  = SHA1(server_nonce + new_nonce)[12, 8] + SHA1(new_nonce + new_nonce) + new_nonce[0, 4]
  """
  @spec keys(<<_::128>>, <<_::256>>) :: keys()
  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  def keys(<<_server::128>> = server_nonce, <<_new::256>> = new_nonce) do
    new_server = :crypto.hash(:sha, [new_nonce, server_nonce])

    <<server_new_head::binary-12, server_new_tail::binary-8>> =
      :crypto.hash(:sha, [server_nonce, new_nonce])

    new_new = :crypto.hash(:sha, [new_nonce, new_nonce])
    <<new_nonce_head::binary-4, _rest::binary>> = new_nonce
    {new_server <> server_new_head, server_new_tail <> new_new <> new_nonce_head}
  end

  @doc "Encrypts `SHA1(data) + data`, padded with `random` bytes to a multiple of 16."
  @spec seal(iodata(), keys(), (non_neg_integer() -> binary())) :: binary()
  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  def seal(data, {key, iv}, random) do
    plain = IO.iodata_to_binary([:crypto.hash(:sha, data), data])

    padding =
      plain
      |> byte_size()
      |> padding_size()
      |> random.()

    IGE.encrypt(plain <> padding, key, iv)
  end

  @doc """
  Decrypts what `seal/3` produced and decodes the TL object in it. Fails when the size isn't
  whole blocks or too short for the SHA1, the padding is 16 bytes or more, or the SHA1 doesn't
  match.
  """
  @spec open(binary(), keys()) :: {:ok, map()} | :error
  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  # The answer comes before any key exists, so anyone on the path can send one of any size.
  def open(encrypted, {key, iv})
      when rem(byte_size(encrypted), 16) == 0 and byte_size(encrypted) > @hash_size do
    <<hash::binary-size(@hash_size), data_and_padding::binary>> = IGE.decrypt(encrypted, key, iv)

    with {:ok, object, padding} <- MTProto.decode_prefix(data_and_padding),
         true <- byte_size(padding) < 16,
         data_size = byte_size(data_and_padding) - byte_size(padding),
         digest = :crypto.hash(:sha, binary_part(data_and_padding, 0, data_size)),
         true <- :crypto.hash_equals(hash, digest) do
      {:ok, object}
    else
      _mismatch -> :error
    end
  end

  def open(_encrypted, _keys), do: :error

  defp padding_size(size), do: rem(16 - rem(size, 16), 16)
end
