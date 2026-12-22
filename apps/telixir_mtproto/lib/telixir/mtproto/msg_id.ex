defmodule Telixir.MTProto.MsgId do
  @moduledoc """
  Client message ids: Unix time in the high 32 bits and the fraction of a second in the low 32
  bits, divisible by 4, and strictly increasing within a session.
  """

  import Bitwise

  @nanos_per_second 1_000_000_000

  @doc """
  The next id after `last` (0 for none), for a clock `offset` seconds behind the server and
  the current time `now_ns` in nanoseconds.

  ## Examples

      iex> Telixir.MTProto.MsgId.next(0, 0, 1_700_000_000_500_000_000)
      7_301_444_405_347_483_648

      iex> Telixir.MTProto.MsgId.next(7_301_444_405_347_483_648, 0, 1_700_000_000_500_000_000)
      7_301_444_405_347_483_652

  """
  @spec next(non_neg_integer(), integer(), integer()) :: pos_integer()
  def next(last, offset, now_ns \\ System.os_time(:nanosecond))
      when is_integer(last) and is_integer(offset) and is_integer(now_ns) do
    server_ns = now_ns + offset * @nanos_per_second
    seconds = div(server_ns, @nanos_per_second)
    fraction = div(rem(server_ns, @nanos_per_second) <<< 32, @nanos_per_second)
    candidate = bor(seconds <<< 32, fraction) &&& bnot(3)
    if candidate > last, do: candidate, else: last + 4
  end
end
