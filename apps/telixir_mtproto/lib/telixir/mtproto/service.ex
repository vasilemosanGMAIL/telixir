defmodule Telixir.MTProto.Service do
  @moduledoc """
  Sorts the bodies of received messages, and builds the service messages the client sends.

  `rpc_result`, `msg_container` and `message` are commented out in the TDLib schema (their
  `Object` and `%Message` fields don't fit plain TL), so they are framed here by hand.
  `rpc_result` is not decoded further: its result goes back to the caller as raw bytes, and
  the caller decodes it (`Telixir.TL.Api.decode_result/2`), which keeps that work out of the session
  process. `gzip_packed` results are unpacked here (with the size cap of
  `Telixir.TL.Binary.gunzip!/2`), and `rpc_error` results become `{:rpc_error, code, message}`.
  """

  alias Telixir.TL.Binary
  alias Telixir.TL.MTProto

  @rpc_result 0xF35C6D01
  @msg_container 0x73F1F8DC
  @gzip_packed 0x3072CFA1
  @rpc_error 0x2144CA19

  @typedoc "One message inside a container."
  @type inner :: %{msg_id: integer(), seq_no: non_neg_integer(), body: binary()}

  @typedoc "The result of a call: raw TL bytes, an RPC error, or bytes that don't decode."
  @type result ::
          {:ok, binary()}
          | {:rpc_error, integer(), String.t()}
          | {:invalid, Telixir.TL.DecodeError.t()}

  @typedoc "What a received body is."
  @type kind ::
          {:container, [inner()]}
          | {:rpc_result, integer(), result()}
          | {:service, map()}
          | {:update, binary()}
          | {:invalid, Telixir.TL.DecodeError.t()}

  @doc """
  Sorts one message body. Anything that isn't an MTProto service object is an update for the
  layer above.

  ## Examples

      iex> Telixir.MTProto.Service.classify(<<0xF35C6D01::little-32, 8::little-64, "data">>)
      {:rpc_result, 8, {:ok, "data"}}

      iex> Telixir.MTProto.Service.classify(<<0x347773C5::little-32, 1::little-64, 2::little-64>>)
      {:service, %{_: :pong, msg_id: 1, ping_id: 2}}

  """
  @spec classify(binary()) :: kind()
  def classify(<<@msg_container::little-32, count::little-32, rest::binary>>) do
    case unpack(rest, count, []) do
      {:ok, messages} -> {:container, messages}
      :error -> {:invalid, %Telixir.TL.DecodeError{reason: :malformed}}
    end
  end

  def classify(<<@rpc_result::little-32, req_msg_id::little-64, result::binary>>),
    do: {:rpc_result, req_msg_id, result(result)}

  def classify(<<@gzip_packed::little-32, _rest::binary>> = body) do
    case unzip(body) do
      {:ok, inflated} -> classify(inflated)
      {:error, error} -> {:invalid, error}
    end
  end

  # Most bodies here are updates (Telixir.TL.Api objects): told apart by their constructor id, so
  # the
  # MTProto decoder isn't run (and doesn't raise and rescue) for each one.
  def classify(body) when byte_size(body) >= 4 do
    if MTProto.known?(body), do: service(body), else: {:update, body}
  end

  def classify(body), do: service(body)

  defp service(body) do
    case MTProto.decode(body) do
      {:ok, object} -> {:service, object}
      {:error, %Telixir.TL.DecodeError{reason: {:unknown_constructor, _id}}} -> {:update, body}
      {:error, error} -> {:invalid, error}
    end
  end

  @doc """
  Whether a message needs an acknowledgement: content-related messages have odd `seq_no`.
  """
  @spec content_related?(non_neg_integer()) :: boolean()
  def content_related?(seq_no), do: rem(seq_no, 2) == 1

  @doc "A `msgs_ack` body for server message ids."
  @spec ack([integer()]) :: nonempty_list(iodata())
  def ack(msg_ids), do: MTProto.encode(%{_: :msgs_ack, msg_ids: msg_ids})

  @doc """
  A `get_future_salts` body (`Telixir.MTProto.Session.Salts`), for 32 salts: about a day and a half.
  """
  @spec future_salts() :: nonempty_list(iodata())
  def future_salts, do: MTProto.encode(%{_: :get_future_salts, num: 32})

  @doc "A `msg_resend_req` body: asks the server to send its messages `msg_ids` again."
  @spec resend_request([integer()]) :: nonempty_list(iodata())
  def resend_request(msg_ids), do: MTProto.encode(%{_: :msg_resend_req, msg_ids: msg_ids})

  @doc """
  A `msgs_state_info` body answering message `req_msg_id`: one status byte per message asked
  about (`Telixir.MTProto.Session.Seen.statuses/2`).
  """
  @spec state_info(integer(), binary()) :: nonempty_list(iodata())
  def state_info(req_msg_id, statuses),
    do: MTProto.encode(%{_: :msgs_state_info, req_msg_id: req_msg_id, info: statuses})

  @doc """
  A container body for already numbered messages.

  ## Examples

      iex> [%{msg_id: 4, seq_no: 1, body: "abcd"}] |> Telixir.MTProto.Service.container() |> IO.iodata_to_binary()
      <<0xDC, 0xF8, 0xF1, 0x73, 1::little-32, 4::little-64, 1::little-32, 4::little-32, "abcd">>

  """
  @spec container([%{msg_id: integer(), seq_no: non_neg_integer(), body: iodata()}]) ::
          nonempty_list(iodata())
  def container(messages) do
    header = <<@msg_container::little-32, length(messages)::little-32>>

    items =
      for %{msg_id: msg_id, seq_no: seq_no, body: body} <- messages,
          do: [<<msg_id::little-64, seq_no::little-32, IO.iodata_length(body)::little-32>>, body]

    [header | items]
  end

  defp unpack(<<>>, 0, acc), do: {:ok, :lists.reverse(acc)}

  defp unpack(
         <<msg_id::little-64, seq_no::little-32, size::little-32, body::binary-size(size),
           rest::binary>>,
         count,
         acc
       )
       when count > 0,
       do: unpack(rest, count - 1, [%{msg_id: msg_id, seq_no: seq_no, body: body} | acc])

  defp unpack(_rest, _count, _acc), do: :error

  defp result(<<@gzip_packed::little-32, _rest::binary>> = packed) do
    case unzip(packed) do
      {:ok, inflated} -> result(inflated)
      {:error, error} -> {:invalid, error}
    end
  end

  defp result(<<@rpc_error::little-32, _rest::binary>> = error) do
    case MTProto.decode(error) do
      {:ok, %{error_code: code, error_message: message}} -> {:rpc_error, code, message}
      {:error, error} -> {:invalid, error}
    end
  end

  defp result(bytes), do: {:ok, bytes}

  # gzip in gzip saves nothing and isn't sent; a payload that unpacks to itself would never end.
  defp unzip(body) do
    with {:ok, %{packed_data: packed}} <- MTProto.decode(body) do
      case Binary.gunzip!(packed) do
        <<@gzip_packed::little-32, _rest::binary>> -> Binary.malformed!()
        inflated -> {:ok, inflated}
      end
    end
  rescue
    error in Telixir.TL.DecodeError -> {:error, error}
  end
end
