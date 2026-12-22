defmodule Telixir.MTProto.Crypto.PQ do
  @moduledoc """
  Factorises the `pq` the server sends in `resPQ` (a product of two primes below 2^32) with
  Pollard's rho in Brent's variant. Deterministic: it tries `c = 1, 2, ...` until a factor
  appears. A 64-bit `pq` takes about 10 ms, once per key exchange (see `bench/`).

  `pq` arrives before any key exists, so it isn't authenticated: the work is bounded. A `pq`
  of 2^64 or more is refused, a prime one is refused at once (Miller-Rabin with the bases that
  are exact below 2^64; rho would never end on it), and the search stops after a fixed number
  of steps.
  """

  @batch 128
  @limit 0x1_0000_0000_0000_0000
  # Exact for every n below 3.3 * 10^24, so for any 64-bit n.
  @bases [2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37]
  # Rho needs about sqrt(p) <= 2^16 steps for a factor p below 2^32. One budget of 2^20 steps
  # over all tries leaves room, and the worst case (nothing found) stays near 0.5 s of CPU in
  # the session. A try that ends in gcd = n (both factors at once) costs little, so there are
  # several: small squares and products need a third c, or more.
  @budget 0x10_0000
  @tries 8

  @doc """
  Returns `{:ok, {p, q}}` with `p <= q` and `p * q == pq`, or `:error` for a `pq` that isn't
  a product to factor (below 4, 2^64 or more, prime, or not factored within the step limit).

  ## Examples

      iex> Telixir.MTProto.Crypto.PQ.factorize(0x17ED48941A08F981)
      {:ok, {1_229_739_323, 1_402_015_859}}

      iex> Telixir.MTProto.Crypto.PQ.factorize(0xFFFFFFFFFFFFFFC5)
      :error

  """
  @spec factorize(integer()) :: {:ok, {pos_integer(), pos_integer()}} | :error
  def factorize(pq) when is_integer(pq) and pq > 3 and pq < @limit do
    cond do
      rem(pq, 2) == 0 -> pair(pq, 2)
      prime?(pq) -> :error
      true -> factor(pq)
    end
  end

  def factorize(_pq), do: :error

  defp factor(pq) do
    case rho(pq, 1, @budget) do
      :error -> :error
      p -> pair(pq, p)
    end
  end

  defp pair(pq, p) do
    q = div(pq, p)
    {:ok, {min(p, q), max(p, q)}}
  end

  defp rho(_n, c, left) when c > @tries or left <= 0, do: :error

  defp rho(n, c, left) do
    case brent(n, c, 2, 1, left) do
      {:found, factor} -> factor
      {:retry, rest} -> rho(n, c + 1, rest)
    end
  end

  # One round of Brent: advance `y` by `r` steps, then multiply |x - y| products in batches
  # and take one gcd per batch, about 2r steps. `r` doubles each round, within `left` steps.
  defp brent(_n, _c, _x, r, left) when 2 * r > left, do: {:retry, 0}

  defp brent(n, c, x, r, left) do
    walked = walk(x, r, n, c)
    rest = left - 2 * r

    case batches(x, walked, n, c, r, 0) do
      {1, last} -> brent(n, c, last, r * 2, rest)
      {:backtrack, ys} -> found(backtrack(x, ys, n, c), n, rest)
      {factor, _last} -> found(factor, n, rest)
    end
  end

  defp found(factor, n, rest) when factor in [1, n], do: {:retry, rest}
  defp found(factor, _n, _rest), do: {:found, factor}

  defp batches(_x, y, _n, _c, r, k) when k >= r, do: {1, y}

  defp batches(x, y, n, c, r, k) do
    steps = min(@batch, r - k)
    {last, product} = multiply(x, y, n, c, steps, 1)

    case Integer.gcd(product, n) do
      1 -> batches(x, last, n, c, r, k + steps)
      ^n -> {:backtrack, y}
      factor -> {factor, last}
    end
  end

  defp multiply(_x, y, _n, _c, 0, product), do: {y, product}

  defp multiply(x, y, n, c, steps, product) do
    next = step(y, n, c)
    multiply(x, next, n, c, steps - 1, rem(product * abs(x - next), n))
  end

  # The batch product hit n: redo it one step at a time to find the factor.
  defp backtrack(x, ys, n, c) do
    next = step(ys, n, c)
    distance = abs(x - next)

    case Integer.gcd(distance, n) do
      1 -> backtrack(x, next, n, c)
      factor -> factor
    end
  end

  defp walk(y, 0, _n, _c), do: y
  defp walk(y, steps, n, c), do: walk(step(y, n, c), steps - 1, n, c)

  defp step(y, n, c), do: rem(y * y + c, n)

  # Miller-Rabin with fixed bases: exact below 2^64 (n is odd and above 3 here).
  defp prime?(n) do
    {d, s} = split_power_of_two(n - 1, 0)
    Enum.all?(@bases, &(rem(&1, n) == 0 or witness_passes?(&1, d, s, n)))
  end

  defp split_power_of_two(d, s) when rem(d, 2) == 0, do: split_power_of_two(div(d, 2), s + 1)
  defp split_power_of_two(d, s), do: {d, s}

  defp witness_passes?(a, d, s, n) do
    x = power(a, d, n)
    x == 1 or x == n - 1 or squares_reach_minus_one?(x, s - 1, n)
  end

  defp squares_reach_minus_one?(_x, 0, _n), do: false

  defp squares_reach_minus_one?(x, remaining, n) do
    squared = rem(x * x, n)
    squared == n - 1 or (squared != 1 and squares_reach_minus_one?(squared, remaining - 1, n))
  end

  defp power(_base, 0, _n), do: 1

  defp power(base, exponent, n) do
    half = power(rem(base * base, n), div(exponent, 2), n)
    if rem(exponent, 2) == 1, do: rem(half * base, n), else: half
  end
end
