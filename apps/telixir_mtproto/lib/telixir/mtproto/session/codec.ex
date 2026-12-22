defmodule Telixir.MTProto.Session.Codec do
  @moduledoc """
  Encodes a `Telixir.TL.Api` request and decodes its result, in the caller's process
  (`Telixir.MTProto.Session.invoke/3`).

  A field of the wrong type (a phone as an integer, say) is a programmer error, so it raises.
  The encoder's own exception quotes the value (a `FunctionClauseError` keeps the arguments),
  and the value may be a secret: `encode!/1` raises an `ArgumentError` that names the request
  and the encoder's exception instead, with the stack trace's arguments replaced by their
  count.
  """

  alias Telixir.MTProto.Error
  alias Telixir.TL.Api

  @typedoc "A `Telixir.TL.Api` function call, such as `%{_: :\"help.getNearestDc\"}`."
  @type request :: Api.object()

  @doc """
  Encodes `request`. Raises `ArgumentError`, without the value, when a field has the wrong
  type.

  ## Examples

      iex> Telixir.MTProto.Session.Codec.encode!(%{_: :"help.getNearestDc"}) |> IO.iodata_length()
      4
      iex> Telixir.MTProto.Session.Codec.encode!(%{_: :"contacts.resolvePhone", phone: 123})
      ** (ArgumentError) can't encode :"contacts.resolvePhone": a field has a value of the wrong type (FunctionClauseError; values aren't shown)

  """
  @spec encode!(request()) :: nonempty_list(iodata())
  def encode!(request) do
    Api.encode(request)
  rescue
    exception ->
      name = request[:_]
      module = exception.__struct__
      stack = arity_only(__STACKTRACE__)

      message =
        "can't encode #{inspect(name)}: a field has a value of the wrong type " <>
          "(#{inspect(module)}; values aren't shown)"

      reraise ArgumentError, [message: message], stack
  end

  @doc "Decodes the result `bytes` of `request`."
  @spec decode(request(), binary()) :: {:ok, term()} | {:error, Error.t()}
  def decode(request, bytes) do
    case Api.decode_result(request, bytes) do
      {:ok, value} -> {:ok, value}
      {:error, error} -> {:error, Error.new({:decode, error.reason})}
    end
  end

  defp arity_only(stack) do
    for entry <- stack do
      case entry do
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), location}

        other ->
          other
      end
    end
  end
end
