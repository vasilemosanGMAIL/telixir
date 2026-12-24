defmodule Telixir.TL.Codec do
  @moduledoc """
  Runtime half of the generated schema modules (`Telixir.TL.Api`, `Telixir.TL.MTProto`).

  Generated code keeps the per-constructor work (dispatch, field layout); this module holds the
  shared wrappers around it: turning decode failures into `Telixir.TL.DecodeError`, checking that no
  bytes are left over, and inflating `gzip_packed`.

  A schema module exports two hidden hooks used here: `__object__/1` (decode one boxed object to
  `{value, rest}`) and `__result__/3` (decode the result of a function call).
  """

  alias Telixir.TL.Binary

  @gzip_packed 0x3072CFA1
  # The process dictionary key of how many gzip_packed objects are being decoded, one in
  # another, and the most allowed. Telegram has no use for even two.
  @gzip_depth {__MODULE__, :gzip_depth}
  @max_gzip_depth 4

  @typedoc "A module generated with `use Telixir.TL.Schema`."
  @type schema :: module()

  @typedoc "A TL object or function call."
  @type object :: %{required(:_) => atom(), optional(atom()) => term()}

  @doc "Decodes exactly one boxed object. See `Telixir.TL.Api.decode/1`."
  @spec decode(schema(), binary()) :: {:ok, term()} | {:error, Telixir.TL.DecodeError.t()}
  def decode(schema, binary) do
    {:ok, decode!(schema, binary)}
  rescue
    error in Telixir.TL.DecodeError -> {:error, error}
  end

  @doc "Like `decode/2`, but raises `Telixir.TL.DecodeError`."
  @spec decode!(schema(), binary()) :: term()
  def decode!(schema, binary) when is_binary(binary) do
    binary
    |> schema.__object__()
    |> exact!()
  rescue
    error in [MatchError, CaseClauseError, FunctionClauseError] ->
      malformed!(error, __STACKTRACE__)
  end

  @doc """
  Decodes one boxed object at the start of `binary` and returns the bytes after it. See
  `Telixir.TL.Api.decode_prefix/1`.
  """
  @spec decode_prefix(schema(), binary()) ::
          {:ok, term(), binary()} | {:error, Telixir.TL.DecodeError.t()}
  def decode_prefix(schema, binary) when is_binary(binary) do
    {value, rest} = schema.__object__(binary)
    {:ok, value, rest}
  rescue
    error in Telixir.TL.DecodeError -> {:error, error}
    error in [MatchError, CaseClauseError, FunctionClauseError] -> {:error, malformed(error)}
  end

  @doc "Decodes the result of `request`. See `Telixir.TL.Api.decode_result/2`."
  @spec decode_result(schema(), object(), binary()) ::
          {:ok, term()} | {:error, Telixir.TL.DecodeError.t()}
  def decode_result(schema, request, binary) do
    {:ok, decode_result!(schema, request, binary)}
  rescue
    error in Telixir.TL.DecodeError -> {:error, error}
  end

  @doc "Like `decode_result/3`, but raises `Telixir.TL.DecodeError`."
  @spec decode_result!(schema(), object(), binary()) :: term()
  def decode_result!(schema, %{_: name} = request, binary) when is_binary(binary) do
    name
    |> schema.__result__(request, binary)
    |> exact!()
  rescue
    error in [MatchError, CaseClauseError, FunctionClauseError] ->
      malformed!(error, __STACKTRACE__)
  end

  @doc """
  Encodes `object` without its constructor id (a bare type), as needed for example to hash a
  `rsa_public_key`.
  """
  @spec encode_bare(schema(), object()) :: binary()
  def encode_bare(schema, object) do
    <<_id::32, body::binary>> =
      object
      |> schema.encode()
      |> IO.iodata_to_binary()

    body
  end

  @doc """
  Decodes a `gzip_packed` object with `decoder`, which must consume the whole inflated payload.
  Returns `{value, rest}` where `rest` follows the packed object.

  Past 4 of them, one in another, it raises `Telixir.TL.DecodeError`: a payload can unpack to
  itself, and decoding it would never end.
  """
  @spec gunzip_object(binary(), (binary() -> {term(), binary()})) :: {term(), binary()}
  def gunzip_object(<<@gzip_packed::little-32, rest::binary>>, decoder) do
    {packed, tail} = Binary.decode_string!(rest)
    depth = Process.get(@gzip_depth, 0)
    if depth >= @max_gzip_depth, do: Binary.malformed!()
    Process.put(@gzip_depth, depth + 1)

    try do
      value =
        packed
        |> Binary.gunzip!()
        |> decoder.()
        |> exact!()

      {value, tail}
    after
      Process.put(@gzip_depth, depth)
    end
  end

  @doc false
  # The names of the bits set in `masked` (one flag word, masked to its `true` flags), from
  # `names` (bit => name), in bit order, which is schema order for every grouped constructor,
  # followed by `tail`. Only the set bits are visited: usually none to three.
  @spec set_flags(non_neg_integer(), %{pos_integer() => atom()}, [atom()]) :: [atom()]
  def set_flags(0, _names, tail), do: tail

  def set_flags(masked, names, tail) do
    masked
    |> set_bits(names, [])
    |> :lists.reverse(tail)
  end

  defp set_bits(0, _names, acc), do: acc

  defp set_bits(masked, names, acc) do
    low = :erlang.band(masked, -masked)
    set_bits(:erlang.bxor(masked, low), names, [:erlang.map_get(low, names) | acc])
  end

  @doc false
  # Builds a templated constructor (Telixir.TL.Schema.Codegen.templated?/1): an optional field
  # goes in
  # when it was there; `nil`, its default in the template, when not.
  @spec put_present(map(), atom(), term()) :: map()
  def put_present(map, _key, nil), do: map
  def put_present(map, key, value), do: :maps.put(key, value, map)

  @doc false
  # Encoding a grouped constructor: its `:flags` list, refusing a name it doesn't have (a
  # misspelled flag would otherwise just be left out).
  @spec flags!(map(), [atom()], atom()) :: [atom()]
  def flags!(object, known, name) do
    case Map.get(object, :flags) do
      nil ->
        []

      flags when is_list(flags) ->
        case flags -- known do
          [] -> flags
          unknown -> raise ArgumentError, "#{name} has no flag #{inspect(hd(unknown))}"
        end
    end
  end

  @doc "Raises `Telixir.TL.DecodeError` for an unknown constructor id."
  @spec unknown!(non_neg_integer()) :: no_return()
  def unknown!(id), do: raise(Telixir.TL.DecodeError, reason: {:unknown_constructor, id})

  @doc """
  Returns `value` from `{value, rest}` when `rest` is empty, otherwise raises `Telixir.TL.DecodeError`
  with reason `{:trailing_bytes, count}`.
  """
  @spec exact!({value, <<>>}) :: value when value: term()
  def exact!({value, <<>>}), do: value

  def exact!({_value, rest}),
    do: raise(Telixir.TL.DecodeError, reason: {:trailing_bytes, byte_size(rest)})

  defp malformed(_error), do: %Telixir.TL.DecodeError{reason: :malformed}

  @spec malformed!(Exception.t(), Exception.stacktrace()) :: no_return()
  defp malformed!(_error, stacktrace),
    do: reraise(Telixir.TL.DecodeError, [reason: :malformed], stacktrace)
end
