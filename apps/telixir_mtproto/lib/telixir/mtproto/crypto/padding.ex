defmodule Telixir.MTProto.Crypto.Padding do
  @moduledoc """
  Random bytes for message padding, drawn from a per-process buffer.

  Every encrypted message needs 12 to 27 random padding bytes. One
  `:crypto.strong_rand_bytes/1` call per message costs more than the bytes themselves
  (0.28 µs against 0.04 µs from the buffer), and the call stops scaling across schedulers:
  16-byte calls fall from 2.8 M/s on one process to 1.1 M/s on 24
  (`bench/crypto_contention.exs`). So the bytes come from
  `:crypto.strong_rand_bytes/1` in 256-byte batches, kept in the calling process's
  dictionary and handed out once each, never twice.

  The batch is small because every session keeps what is left of it while idle: 4096 bytes
  were a sixth of an idle account's memory. 256 bytes still serve about a dozen messages per
  call: 0.12 µs per message against 0.08 µs with 4096, and 17 M/s on 24 processes
  (`bench/account_memory.exs`).

  Use it only for padding. The buffer lives in the process dictionary, which crash reports
  print; padding is encrypted and carries no secret, but keys, nonces and session ids must
  come straight from `:crypto.strong_rand_bytes/1`.
  """

  @batch 256
  @key {__MODULE__, :buffer}

  @doc """
  Returns `count` random bytes, each handed out once.

  ## Examples

      iex> byte_size(Telixir.MTProto.Crypto.Padding.bytes(16))
      16

  """
  @spec bytes(non_neg_integer()) :: binary()
  def bytes(count) when count > @batch, do: :crypto.strong_rand_bytes(count)

  def bytes(count) when is_integer(count) and count >= 0 do
    pool = pool(count)
    {out, rest} = :erlang.split_binary(pool, count)
    Process.put(@key, rest)
    out
  end

  # What is left in the buffer, or a new batch when that's too short.
  defp pool(count) do
    case Process.get(@key, <<>>) do
      left when byte_size(left) >= count -> left
      _short -> :crypto.strong_rand_bytes(@batch)
    end
  end
end
