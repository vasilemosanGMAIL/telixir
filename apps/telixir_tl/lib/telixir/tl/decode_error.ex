defmodule Telixir.TL.DecodeError do
  @moduledoc """
  Raised (by `!` functions) or returned when bytes are not a valid TL object.

  `reason` is one of:

    * `:malformed` - the bytes end early or don't fit the expected layout
    * `{:unknown_constructor, id}` - a constructor id this schema doesn't define
    * `{:trailing_bytes, count}` - the object decoded but `count` bytes were left over
    * `:bad_gzip` - a `gzip_packed` payload didn't inflate
    * `:gzip_too_large` - a `gzip_packed` payload inflated past the size limit
  """

  defexception [:reason]

  @type reason ::
          :malformed
          | :bad_gzip
          | :gzip_too_large
          | {:unknown_constructor, non_neg_integer()}
          | {:trailing_bytes, pos_integer()}

  @type t :: %__MODULE__{reason: reason()}

  @impl Exception
  def message(%__MODULE__{reason: {:unknown_constructor, id}}),
    do: "unknown TL constructor 0x" <> Integer.to_string(id, 16)

  def message(%__MODULE__{reason: {:trailing_bytes, count}}),
    do: "#{count} bytes left after the TL object"

  def message(%__MODULE__{reason: :bad_gzip}), do: "gzip_packed payload could not be inflated"

  def message(%__MODULE__{reason: :gzip_too_large}),
    do: "gzip_packed payload inflates past the size limit"

  def message(%__MODULE__{reason: :malformed}), do: "malformed or truncated TL data"
end
