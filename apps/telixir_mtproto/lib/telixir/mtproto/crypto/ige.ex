defmodule Telixir.MTProto.Crypto.IGE do
  @moduledoc """
  AES-256 in IGE mode, as MTProto uses it.

      y(i) = AES(x(i) xor y(i-1)) xor x(i-1)

  The 32-byte IV is Telegram's layout: the first half is `y(0)`, the previous ciphertext block,
  and the second half `x(0)`, the previous plaintext block.

  OTP has no IGE cipher, so it's built from OpenSSL's AES modes:

    * **Encryption is AES-256-CBC.** With `z(i) = y(i) xor x(i-1)`, the definition becomes
      `z(i) = AES((x(i) xor x(i-2)) xor z(i-1))`, where `x(-1)` is zero and `z(0) = y(0)`.
      That's CBC over the blocks `x(i) xor x(i-2)`, which are all known up front. Then
      `y(i) = z(i) xor x(i-1)`. It runs in 16 KiB chunks through one CBC state: every XOR
      operand is a flat slice of the input (`:crypto.exor/2` copies iodata operands, and its
      own output past 20 KB), so a 512 KiB message isn't copied about eight times
      (`bench/crypto_paths.exs`). `encrypt_iodata/3` returns the chunks as they
      are, for a socket.
    * **Decryption stays block by block** on AES-256-ECB. Each block's input depends on the
      plaintext just decrypted, and no OpenSSL mode chains AES decryption that way. The key
      schedule is built once per call (`:crypto.crypto_init/3`), and the XORs are four 32-bit
      integer lanes in the binary match (no NIF call each).
  """

  @chunk 16_384

  @typedoc "Data whose size is a multiple of 16 bytes."
  @type blocks :: binary()

  @doc """
  Encrypts `data` (a multiple of 16 bytes) with a 32-byte key and a 32-byte IV.

  ## Examples

      iex> key = :binary.copy(<<1>>, 32)
      iex> iv = :binary.copy(<<2>>, 32)
      iex> encrypted = Telixir.MTProto.Crypto.IGE.encrypt("sixteen byte msg", key, iv)
      iex> Telixir.MTProto.Crypto.IGE.decrypt(encrypted, key, iv)
      "sixteen byte msg"

  """
  @spec encrypt(blocks(), <<_::256>>, <<_::256>>) :: blocks()
  def encrypt(data, key, iv) do
    case encrypt_iodata(data, key, iv) do
      [single] -> single
      chunks -> IO.iodata_to_binary(chunks)
    end
  end

  @doc """
  Like `encrypt/3`, but returns the ciphertext as a list of chunks (16 KiB each, in order),
  without joining them: `:gen_tcp.send/2` and hashes take it as it is.
  """
  @spec encrypt_iodata(blocks(), <<_::256>>, <<_::256>>) :: [binary(), ...]
  def encrypt_iodata(<<>>, <<_key::256>>, <<_iv::256>>), do: [<<>>]

  # AES-256-CBC here is a building block of IGE, not the cipher mode: the output is exactly
  # IGE's (see the moduledoc), and MTProto authenticates messages with msg_key.
  # sobelow_skip ["Crypto.WeakCipher"]
  def encrypt_iodata(data, <<_key::256>> = key, <<y0::binary-16, x0::binary-16>>)
      when rem(byte_size(data), 16) == 0 do
    state = :crypto.crypto_init(:aes_256_cbc, key, y0, true)
    size = byte_size(data)
    first = min(@chunk, size)
    head = binary_part(data, 0, first)
    # x(i-2) and x(i-1) of the first chunk: zero, x(0), then the data itself. Only this
    # chunk is copied; later ones read both from `data`.
    previous = <<0::128, x0::binary, head::binary>>
    two_back = binary_part(previous, 0, first)
    one_back = binary_part(previous, 16, first)
    out = chunk(state, head, two_back, one_back)
    chunks(data, state, first, size, [out])
  end

  @doc "Decrypts what `encrypt/3` produced."
  @spec decrypt(blocks(), <<_::256>>, <<_::256>>) :: binary()
  # AES-256-ECB on single 16-byte blocks is the building block of IGE (OTP has no IGE mode).
  # sobelow_skip ["Crypto.WeakCipher"]
  def decrypt(data, <<_key::256>> = key, <<y0::binary-16, x0::binary-16>>)
      when rem(byte_size(data), 16) == 0 do
    state = :crypto.crypto_init(:aes_256_ecb, key, false)
    <<p1::32, p2::32, p3::32, p4::32>> = y0
    <<x1::32, x2::32, x3::32, x4::32>> = x0
    decrypt_blocks(data, state, p1, p2, p3, p4, x1, x2, x3, x4, <<>>)
  end

  defp chunks(_data, _state, offset, size, acc) when offset >= size, do: :lists.reverse(acc)

  defp chunks(data, state, offset, size, acc) do
    length = min(@chunk, size - offset)
    current = binary_part(data, offset, length)
    two_back = binary_part(data, offset - 32, length)
    one_back = binary_part(data, offset - 16, length)
    out = chunk(state, current, two_back, one_back)
    chunks(data, state, offset + length, size, [out | acc])
  end

  defp chunk(state, current, two_back, one_back) do
    input = :crypto.exor(current, two_back)
    chained = :crypto.crypto_update(state, input)
    :crypto.exor(chained, one_back)
  end

  # x(i) = AES-1(y(i) xor x(i-1)) xor y(i-1), each XOR as four 32-bit lanes: small integers,
  # no NIF call. y(i-1) and x(i-1) travel as eight integers, and one match context walks
  # `data`, so a block builds only the AES input and output (16 bytes each) and appends to
  # `acc` in place. Eight lanes as arguments is what keeps them off the heap (a tuple or a
  # binary per block costs more than the NIF calls it saves,
  # bench/crypto_paths.exs), hence the arity.
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  defp decrypt_blocks(
         <<y1::32, y2::32, y3::32, y4::32, rest::binary>>,
         state,
         p1,
         p2,
         p3,
         p4,
         x1,
         x2,
         x3,
         x4,
         acc
       ) do
    input =
      <<Bitwise.bxor(y1, x1)::32, Bitwise.bxor(y2, x2)::32, Bitwise.bxor(y3, x3)::32,
        Bitwise.bxor(y4, x4)::32>>

    <<o1::32, o2::32, o3::32, o4::32>> = :crypto.crypto_update(state, input)
    n1 = Bitwise.bxor(o1, p1)
    n2 = Bitwise.bxor(o2, p2)
    n3 = Bitwise.bxor(o3, p3)
    n4 = Bitwise.bxor(o4, p4)
    next = <<acc::binary, n1::32, n2::32, n3::32, n4::32>>
    decrypt_blocks(rest, state, y1, y2, y3, y4, n1, n2, n3, n4, next)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  defp decrypt_blocks(<<>>, _state, _p1, _p2, _p3, _p4, _x1, _x2, _x3, _x4, acc), do: acc
end
