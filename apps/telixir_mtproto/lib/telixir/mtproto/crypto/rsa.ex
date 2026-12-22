defmodule Telixir.MTProto.Crypto.RSA do
  @moduledoc """
  Telegram's server RSA keys and the RSA_PAD scheme used to send `p_q_inner_data` in the
  auth key exchange.

  The built-in keys are Telegram's current production and test keys. Each key's fingerprint is
  computed from its modulus (the low 64 bits of SHA1 of the TL `rsa_public_key`), and
  `select/2` matches it against the fingerprints the server offers in `resPQ`, so a wrong
  modulus can't be used by mistake.
  """

  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.TL.Binary

  @enforce_keys [:n, :e, :fingerprint]
  defstruct [:n, :e, :fingerprint]

  @typedoc "An RSA public key: modulus, exponent and Telegram fingerprint (a signed long)."
  @type t :: %__MODULE__{n: pos_integer(), e: pos_integer(), fingerprint: integer()}

  @typedoc "A source of random bytes: called with a byte count."
  @type random :: (pos_integer() -> binary())

  @size 256
  @max_data 144
  @padded 192

  # Telegram's current keys (offered by the servers in resPQ as of layer 232):
  # production, fingerprint 0xd09d1d85de64fd85, and test DCs, fingerprint 0xb25898df208d2603.
  @production_modulus """
  e8bb3305c0b52c6cf2afdf7637313489e63e05268e5badb601af417786472e5f93b85438968e20e6729a301c0afc121b\
  f7151f834436f7fda680847a66bf64accec78ee21c0b316f0edafe2f41908da7bd1f4a5107638eeb67040ace472a14f9\
  0d9f7c2b7def99688ba3073adb5750bb02964902a359fe745d8170e36876d4fd8a5d41b2a76cbff9a13267eb9580b2d0\
  6d10357448d20d9da2191cb5d8c93982961cdfdeda629e37f1fb09a0722027696032fe61ed663db7a37f6f263d370f69\
  db53a0dc0a1748bdaaff6209d5645485e6e001d1953255757e4b8e42813347b11da6ab500fd0ace7e6dfa3736199ccaf\
  9397ed0745a427dcfa6cd67bcb1acff3\
  """

  @test_modulus """
  c8c11d635691fac091dd9489aedced2932aa8a0bcefef05fa800892d9b52ed03200865c9e97211cb2ee6c7ae96d3fb0e\
  15aeffd66019b44a08a240cfdd2868a85e1f54d6fa5deaa041f6941ddf302690d61dc476385c2fa655142353cb4e4b59\
  f6e5b6584db76fe8b1370263246c010c93d011014113ebdf987d093f9d37c2be48352d69a1683f8f6e6c2167983c761e\
  3ab169fde5daaa12123fa1beab621e4da5935e9c198f82f35eae583a99386d8110ea6bd1abb0f568759f62694419ea5f\
  69847c43462abef858b4cb5edc84e7b9226cd7bd7e183aa974a712c079dde85b9dc063b8a5c08e8f859c0ee5dcd824c7\
  807f20153361a7f63cfd2a433a1be7f5\
  """

  @doc "Builds a key from its modulus and exponent and computes its fingerprint."
  @spec new(pos_integer(), pos_integer()) :: t()
  def new(n, e) when is_integer(n) and is_integer(e) do
    %__MODULE__{n: n, e: e, fingerprint: fingerprint(n, e)}
  end

  @doc """
  Telegram's built-in server keys (production and test).

  ## Examples

      iex> for key <- Telixir.MTProto.Crypto.RSA.keys(), do: <<key.fingerprint::64>> |> Base.encode16(case: :lower)
      ["d09d1d85de64fd85", "b25898df208d2603"]

  """
  @spec keys() :: [t()]
  def keys do
    for modulus <- [@production_modulus, @test_modulus],
        do: modulus_key(modulus)
  end

  defp modulus_key(hex) do
    hex
    |> String.to_integer(16)
    |> new(65_537)
  end

  @doc """
  Reads a public key in PEM: PKCS#1 (`BEGIN RSA PUBLIC KEY`, as `help.getCdnConfig` sends the
  keys of CDN DCs) or SubjectPublicKeyInfo (`BEGIN PUBLIC KEY`). Anything else is `:error`.

  ## Examples

      iex> Telixir.MTProto.Crypto.RSA.from_pem("not a key")
      :error

  """
  @spec from_pem(String.t()) :: {:ok, t()} | :error
  def from_pem(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [entry] -> entry_key(entry)
      _none_or_many -> :error
    end
  end

  defp entry_key({type, _der, :not_encrypted} = entry)
       when type in [:RSAPublicKey, :SubjectPublicKeyInfo] do
    case :public_key.pem_entry_decode(entry) do
      {:RSAPublicKey, n, e} when is_integer(n) and n > 0 and is_integer(e) and e > 0 ->
        {:ok, new(n, e)}

      _other_key ->
        :error
    end
  rescue
    _malformed -> :error
  end

  defp entry_key(_entry), do: :error

  @doc "Returns the first of `keys` whose fingerprint the server offered."
  @spec select([t()], [integer()]) :: {:ok, t()} | :error
  def select(keys, fingerprints) do
    case Enum.find(keys, &(&1.fingerprint in fingerprints)) do
      nil -> :error
      key -> {:ok, key}
    end
  end

  @doc """
  Encrypts `data` (iodata, at most 144 bytes) for `key` with RSA_PAD, returning 256 bytes.

  `random` supplies the padding (first) and each temporary AES key; tests pass a fixed
  sequence to compare with other implementations.
  """
  @spec encrypt_pad(iodata(), t(), random()) :: <<_::2048>>
  def encrypt_pad(data, %__MODULE__{} = key, random \\ &:crypto.strong_rand_bytes/1) do
    case IO.iodata_to_binary(data) do
      bytes when byte_size(bytes) <= @max_data ->
        padding = random.(@padded - byte_size(bytes))
        pad_with_key(bytes <> padding, key, random)
    end
  end

  @doc "Raw RSA: `value^e mod n` as 256 big-endian bytes."
  @spec raw_encrypt(binary(), t()) :: <<_::2048>>
  def raw_encrypt(value, %__MODULE__{n: n, e: e}) do
    value
    |> :crypto.mod_pow(e, n)
    |> left_pad()
  end

  @doc "Left-pads a big-endian number to 256 bytes."
  @spec left_pad(binary()) :: <<_::2048>>
  def left_pad(bytes) when byte_size(bytes) <= @size,
    do: <<0::size((@size - byte_size(bytes)) * 8), bytes::binary>>

  defp pad_with_key(padded, key, random) do
    temp_key = random.(32)
    hash = :crypto.hash(:sha256, [temp_key, padded])
    reversed = reverse_bytes(padded)
    encrypted = IGE.encrypt(reversed <> hash, temp_key, <<0::256>>)
    encrypted_hash = :crypto.hash(:sha256, encrypted)
    candidate = :crypto.exor(temp_key, encrypted_hash) <> encrypted

    if :binary.decode_unsigned(candidate) < key.n,
      do: raw_encrypt(candidate, key),
      else: pad_with_key(padded, key, random)
  end

  # Reading the bytes as a little-endian number and writing it big-endian reverses them.
  defp reverse_bytes(bytes) do
    bits = bit_size(bytes)
    <<value::size(^bits)-little>> = bytes
    <<value::size(bits)-big>>
  end

  defp tl_bytes(number) do
    number
    |> :binary.encode_unsigned()
    |> Binary.encode_string()
  end

  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  defp fingerprint(n, e) do
    serialized = Enum.map([n, e], &tl_bytes/1)

    <<_high::binary-12, low::little-signed-64>> = :crypto.hash(:sha, serialized)
    low
  end
end
