defmodule Telixir.MTProto.Crypto.DH do
  @moduledoc """
  The Diffie-Hellman checks the MTProto spec requires before trusting the server's `g`,
  `dh_prime` and `g_a`, and before sending our `g_b`.

  `dh_prime` must be a 2048-bit safe prime. The prime Telegram has always used is accepted
  directly; any other is tested with Miller-Rabin (p and (p - 1) / 2), which takes some
  milliseconds and happens at most once per exchange.
  """

  import Bitwise

  @rounds 32
  @bits 2048
  @margin bsl(1, @bits - 64)

  # Telegram's DH prime, as its DCs serve it (the test suite compares it with a live DC).
  @known_prime_hex """
  C71CAEB9C6B1C9048E6C522F70F13F73980D40238E3E21C14934D037563D930F48198A0AA7C14058229493D22530F4DB\
  FA336F6E0AC925139543AED44CCE7C3720FD51F69458705AC68CD4FE6B6B13ABDC9746512969328454F18FAF8C595F64\
  2477FE96BB2A941D5BCD1D4AC8CC49880708FA9B378E3C4F3A9060BEE67CF9A4A4A695811051907E162753B56B0F6B41\
  0DBA74D8A84B2A14B3144E0EF1284754FD17ED950D5965B4B9DD46582DB1178D169C6BC465B0D6FF9CA3928FEF5B9AE4\
  E418FC15E83EBEA0F87FA9FF5EED70050DED2849F47BF959D956850CE929851F0D8115F635B105EE2E4E15D04B2454BF\
  6F4FADF034B10403119CD8E3B92FCC5B\
  """
  @known_prime String.to_integer(@known_prime_hex, 16)

  @doc "Telegram's 2048-bit safe prime, as served by its DCs (checked by the test suite)."
  @spec known_prime() :: pos_integer()
  # Parsed on each call (microseconds), so Dialyzer sees an integer rather than a literal.
  def known_prime, do: String.to_integer(@known_prime_hex, 16)

  @doc """
  Checks `g` and `dh_prime` from `server_DH_inner_data`. Returns the name of the first failed
  check, if any.
  """
  @spec check_params(pos_integer(), pos_integer()) :: :ok | {:error, atom()}
  def check_params(g, prime) do
    cond do
      prime < bsl(1, @bits - 1) or prime >= bsl(1, @bits) -> {:error, :prime_size}
      not generator?(g, prime) -> {:error, :generator}
      prime != @known_prime and not safe_prime?(prime) -> {:error, :not_safe_prime}
      true -> :ok
    end
  end

  @doc """
  Checks a public value (`g_a` from the server or our `g_b`):
  `2^(2048-64) <= value <= prime - 2^(2048-64)`, which also implies `1 < value < prime - 1`.
  """
  @spec check_public(non_neg_integer(), pos_integer()) :: :ok | {:error, atom()}
  def check_public(value, prime) when value >= @margin and value <= prime - @margin, do: :ok
  def check_public(_value, _prime), do: {:error, :public_value}

  @doc "`base^exponent mod prime` as an integer."
  @spec power(pos_integer(), pos_integer(), pos_integer()) :: non_neg_integer()
  def power(base, exponent, prime) do
    base
    |> :crypto.mod_pow(exponent, prime)
    |> :binary.decode_unsigned()
  end

  @doc "True when `prime` and `(prime - 1) / 2` both pass Miller-Rabin."
  @spec safe_prime?(pos_integer()) :: boolean()
  def safe_prime?(prime), do: probable_prime?(prime) and probable_prime?(div(prime - 1, 2))

  # g must generate a cyclic subgroup of prime order (p - 1) / 2: spec conditions per g.
  defp generator?(2, p), do: rem(p, 8) == 7
  defp generator?(3, p), do: rem(p, 3) == 2
  defp generator?(4, _p), do: true
  defp generator?(5, p), do: rem(p, 5) in [1, 4]
  defp generator?(6, p), do: rem(p, 24) in [19, 23]
  defp generator?(7, p), do: rem(p, 7) in [3, 5, 6]
  defp generator?(_g, _p), do: false

  defp probable_prime?(n) when n < 4, do: n in [2, 3]
  defp probable_prime?(n) when rem(n, 2) == 0, do: false

  defp probable_prime?(n) do
    {d, s} = split_power_of_two(n - 1, 0)
    Enum.all?(1..@rounds, fn _round -> witness_passes?(random_base(n), d, s, n) end)
  end

  defp split_power_of_two(d, s) when rem(d, 2) == 0, do: split_power_of_two(div(d, 2), s + 1)
  defp split_power_of_two(d, s), do: {d, s}

  defp random_base(n) do
    value =
      @bits
      |> div(8)
      |> :crypto.strong_rand_bytes()
      |> :binary.decode_unsigned()

    2 + rem(value, n - 3)
  end

  defp witness_passes?(a, d, s, n) do
    x = power(a, d, n)
    x == 1 or x == n - 1 or squares_reach_minus_one?(x, s - 1, n)
  end

  defp squares_reach_minus_one?(_x, 0, _n), do: false

  defp squares_reach_minus_one?(x, remaining, n) do
    squared = rem(x * x, n)
    squared == n - 1 or (squared != 1 and squares_reach_minus_one?(squared, remaining - 1, n))
  end
end
