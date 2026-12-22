defmodule Telixir.MTProto.AuthKey do
  @moduledoc """
  A 2048-bit authorization key and the values derived from it.

  `id` is the low 64 bits of SHA1(key), sent in clear before every encrypted message.
  `aux_hash` is the high 64 bits, used in the `new_nonce_hash` checks of the exchange.

  The key is a secret: `inspect/1` shows only the id.
  """

  @derive {Inspect, only: [:id]}
  @enforce_keys [:key, :id, :aux_hash]
  defstruct [:key, :id, :aux_hash]

  @type t :: %__MODULE__{key: <<_::2048>>, id: <<_::64>>, aux_hash: <<_::64>>}

  @doc """
  Wraps a 256-byte key.

  ## Examples

      iex> key = Telixir.MTProto.AuthKey.new(:binary.copy(<<1>>, 256))
      iex> inspect(key)
      "#Telixir.MTProto.AuthKey<id: <<155, 99, 110, 157, 30, 76, 177, 84>>, ...>"

  """
  @spec new(<<_::2048>>) :: t()
  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  def new(<<_bytes::2048>> = key) do
    <<aux_hash::binary-8, _middle::binary-4, id::binary-8>> = :crypto.hash(:sha, key)
    %__MODULE__{key: key, id: id, aux_hash: aux_hash}
  end

  @doc """
  The `new_nonce_hash1/2/3` the server sends in `dh_gen_ok`, `dh_gen_retry` and `dh_gen_fail`:
  the low 128 bits of SHA1(new_nonce, number, aux_hash).
  """
  @spec new_nonce_hash(t(), <<_::256>>, 1..3) :: <<_::128>>
  # SHA1 is what the MTProto spec prescribes here; it is not our choice of hash.
  # sobelow_skip ["Crypto.WeakHash"]
  def new_nonce_hash(%__MODULE__{aux_hash: aux_hash}, <<_nonce::256>> = new_nonce, number) do
    <<_high::binary-4, low::binary-16>> = :crypto.hash(:sha, [new_nonce, number, aux_hash])
    low
  end
end
