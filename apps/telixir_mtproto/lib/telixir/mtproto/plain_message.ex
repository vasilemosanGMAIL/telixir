defmodule Telixir.MTProto.PlainMessage do
  @moduledoc """
  Unencrypted messages, used only for the auth key exchange:
  `auth_key_id = 0` (8 bytes), `msg_id` (8), body length (4), body.
  """

  @doc """
  Wraps a TL body.

  ## Examples

      iex> Telixir.MTProto.PlainMessage.wrap(4, "body") |> IO.iodata_to_binary()
      <<0::64, 4::little-64, 4::little-32, "body">>

  """
  @spec wrap(integer(), iodata()) :: nonempty_list(iodata())
  def wrap(msg_id, body),
    do: [<<0::64, msg_id::little-64, IO.iodata_length(body)::little-32>>, body]

  @doc """
  Unwraps a plain message into `{msg_id, body}`.

  ## Examples

      iex> Telixir.MTProto.PlainMessage.unwrap(<<0::64, 4::little-64, 4::little-32, "body">>)
      {:ok, 4, "body"}

      iex> Telixir.MTProto.PlainMessage.unwrap(<<1::64, 4::little-64, 4::little-32, "body">>)
      :error

  """
  @spec unwrap(binary()) :: {:ok, integer(), binary()} | :error
  def unwrap(<<0::64, msg_id::little-64, size::little-32, body::binary-size(size)>>),
    do: {:ok, msg_id, body}

  def unwrap(_packet), do: :error
end
