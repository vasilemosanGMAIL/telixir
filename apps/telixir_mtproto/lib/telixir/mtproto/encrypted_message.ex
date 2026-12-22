defmodule Telixir.MTProto.EncryptedMessage do
  @moduledoc """
  MTProto 2.0 message encryption ([spec](https://core.telegram.org/mtproto/description)).

  On the wire: `auth_key_id (8) | msg_key (16) | AES-256-IGE(plaintext)`, where

      plaintext = salt (8) | session_id (8) | msg_id (8) | seq_no (4) | length (4) | body | padding
      msg_key   = SHA256(auth_key[88 + x, 32] + plaintext)[8, 16]

  and `x` is 0 for messages the client sends and 8 for messages the server sends. The AES key
  and IV come from `msg_key` and the auth key (`keys/3`). Padding is 12 to 1024 bytes, making
  the plaintext a multiple of 16.

  `decrypt/3` checks everything the spec asks of a received message: the auth key id, the
  recomputed `msg_key` (constant-time), the length and the padding size. Checking the session
  id and the message id is the session's job.
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.MTProto.Crypto.Padding

  @min_padding 12
  @max_padding 1024
  @incremental_hash 32_768

  @typedoc "Who sends the message: decides `x` in the key derivation."
  @type sender :: :client | :server

  @typedoc "The fields around the body."
  @type header :: %{
          salt: <<_::64>>,
          session_id: <<_::64>>,
          msg_id: integer(),
          seq_no: non_neg_integer()
        }

  @typedoc "A decrypted message."
  @type t :: %{
          salt: <<_::64>>,
          session_id: <<_::64>>,
          msg_id: integer(),
          seq_no: non_neg_integer(),
          body: binary()
        }

  @typedoc "Why a received message was rejected."
  @type error :: :auth_key_id_mismatch | :msg_key_mismatch | :bad_length | :bad_padding

  @doc """
  Encrypts `body` (iodata, a multiple of 4 bytes) sent by `sender`. Returns the packet, ready
  for a transport frame. `random` supplies the padding (by default
  `Telixir.MTProto.Crypto.Padding.bytes/1`).
  """
  @spec encrypt(AuthKey.t(), header(), iodata(), sender(), (non_neg_integer() -> binary())) ::
          [binary(), ...]
  def encrypt(%AuthKey{} = auth_key, header, body, sender, random \\ &Padding.bytes/1) do
    size = IO.iodata_length(body)

    # The msg_key input, auth_key[88 + x, 32] + plaintext, is built as one binary and hashed
    # in one call: hashing the key part and the plaintext as iodata would copy the plaintext
    # again (+14% at 16 KiB). The joined binary
    # stays inside this function; the ciphertext is new binaries, so it keeps no reference.
    joined =
      IO.iodata_to_binary([
        msg_key_part(auth_key, sender),
        <<header.salt::binary-8, header.session_id::binary-8, header.msg_id::little-64,
          header.seq_no::little-32, size::little-32>>,
        body,
        random.(padding_size(size))
      ])

    <<_head::binary-8, msg_key::binary-16, _tail::binary-8>> = :crypto.hash(:sha256, joined)
    {key, iv} = keys(auth_key, msg_key, sender)
    plaintext = binary_part(joined, 32, byte_size(joined) - 32)
    # The ciphertext stays in 16 KiB chunks: the socket takes iodata, so nothing joins them.
    [auth_key.id, msg_key | IGE.encrypt_iodata(plaintext, key, iv)]
  end

  @doc "Decrypts a packet sent by `sender` and checks it."
  @spec decrypt(AuthKey.t(), binary(), sender()) :: {:ok, t()} | {:error, error()}
  def decrypt(%AuthKey{id: id} = auth_key, packet, sender) do
    case packet do
      <<^id::binary-8, msg_key::binary-16, encrypted::binary>>
      when rem(byte_size(encrypted), 16) == 0 ->
        {key, iv} = keys(auth_key, msg_key, sender)
        plaintext = IGE.decrypt(encrypted, key, iv)
        check(auth_key, msg_key, plaintext, sender)

      <<^id::binary-8, _rest::binary>> ->
        {:error, :bad_length}

      _other ->
        {:error, :auth_key_id_mismatch}
    end
  end

  @doc """
  The AES key and IV for a message:

      a   = SHA256(msg_key + auth_key[x, 36])
      b   = SHA256(auth_key[40 + x, 36] + msg_key)
      key = a[0, 8] + b[8, 16] + a[24, 8]
      iv  = b[0, 8] + a[8, 16] + b[24, 8]
  """
  @spec keys(AuthKey.t(), <<_::128>>, sender()) :: {<<_::256>>, <<_::256>>}
  def keys(%AuthKey{key: key}, <<_msg_key::128>> = msg_key, sender) do
    {a_part, b_part} = key_parts(key, sender)
    <<a1::binary-8, a2::binary-16, a3::binary-8>> = :crypto.hash(:sha256, [msg_key, a_part])
    <<b1::binary-8, b2::binary-16, b3::binary-8>> = :crypto.hash(:sha256, [b_part, msg_key])
    {a1 <> b2 <> a3, b1 <> a2 <> b3}
  end

  @doc "`msg_key` of a plaintext: bytes 8 to 24 of SHA256(auth_key[88 + x, 32] + plaintext)."
  @spec msg_key(AuthKey.t(), binary(), sender()) :: <<_::128>>
  def msg_key(%AuthKey{} = auth_key, plaintext, sender) do
    part = msg_key_part(auth_key, sender)
    <<_head::binary-8, msg_key::binary-16, _tail::binary-8>> = sha256(part, plaintext)
    msg_key
  end

  defp msg_key_part(%AuthKey{key: <<_skip::binary-88, part::binary-32, _rest::binary>>}, :client),
    do: part

  defp msg_key_part(%AuthKey{key: <<_skip::binary-96, part::binary-32, _rest::binary>>}, :server),
    do: part

  # :crypto.hash/2 joins iodata into one binary first, a copy of the plaintext. From 32 KiB on,
  # hashing the two parts in turn is as fast or faster, without the copy (measured in
  # bench/crypto_paths.exs). A received plaintext is never joined to the key
  # part: its body is a slice of it, handed to the caller, and must not carry auth key bytes
  # along.
  defp sha256(part, plaintext) when byte_size(plaintext) >= @incremental_hash do
    :sha256
    |> :crypto.hash_init()
    |> :crypto.hash_update(part)
    |> :crypto.hash_update(plaintext)
    |> :crypto.hash_final()
  end

  defp sha256(part, plaintext), do: :crypto.hash(:sha256, [part, plaintext])

  defp check(auth_key, msg_key, plaintext, sender) do
    expected = msg_key(auth_key, plaintext, sender)

    with true <- :crypto.hash_equals(expected, msg_key) || {:error, :msg_key_mismatch},
         <<salt::binary-8, session_id::binary-8, msg_id::little-64, seq_no::little-32,
           size::little-32, rest::binary>> <- plaintext,
         {:ok, body} <- body(rest, size) do
      {:ok, %{salt: salt, session_id: session_id, msg_id: msg_id, seq_no: seq_no, body: body}}
    else
      {:error, reason} -> {:error, reason}
      _short -> {:error, :bad_length}
    end
  end

  defp body(rest, size) when rem(size, 4) == 0 and size <= byte_size(rest) do
    padding = byte_size(rest) - size

    if padding in @min_padding..@max_padding,
      do: {:ok, binary_part(rest, 0, size)},
      else: {:error, :bad_padding}
  end

  defp body(_rest, _size), do: {:error, :bad_length}

  # Smallest padding of at least 12 bytes that makes the plaintext (32-byte header + body)
  # a multiple of 16.
  defp padding_size(body_size), do: @min_padding + rem(16 - rem(body_size + @min_padding, 16), 16)

  # The 36 bytes of the auth key from x and from 40 + x: x is 0 for the client, 8 for the server.
  defp key_parts(<<a::binary-36, _gap::binary-4, b::binary-36, _rest::binary>>, :client),
    do: {a, b}

  defp key_parts(
         <<_skip::binary-8, a::binary-36, _gap::binary-4, b::binary-36, _rest::binary>>,
         :server
       ),
       do: {a, b}
end
