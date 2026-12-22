defmodule Telixir.Test.Fake.Wire do
  @moduledoc """
  The bytes between `Telixir.Test.Fake.Server` and the client: MTProto 2.0 encryption with the
  auth key the client was given, the intermediate transport's frames, server message ids,
  and the bodies of answers (`rpc_result`, `rpc_error`, `boolTrue`, vectors).
  """

  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.MsgId
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Transport.Intermediate
  alias Telixir.TL.Api
  alias Telixir.TL.Binary
  alias Telixir.TL.MTProto

  @rpc_result 0xF35C6D01
  @bool_true 0x997275B5

  @typedoc "An answer: a TL object, a vector of them, `true`, or an RPC error."
  @type answer :: map() | [map()] | true | {:error, integer(), String.t()}

  @doc "Decrypts a packet from the client."
  @spec decrypt(Telixir.MTProto.AuthKey.t(), binary()) ::
          {:ok, EncryptedMessage.t()} | {:error, EncryptedMessage.error()}
  def decrypt(key, packet), do: EncryptedMessage.decrypt(key, packet, :client)

  @doc """
  The messages of a decrypted client message: itself, or those of its container (the
  session sends requests that arrive together in one), each in its own copy of the message.
  """
  @spec messages(EncryptedMessage.t()) :: [EncryptedMessage.t()]
  def messages(message) do
    case Service.classify(message.body) do
      {:container, inner} ->
        for item <- inner,
            do: %{message | msg_id: item.msg_id, seq_no: item.seq_no, body: item.body}

      _single ->
        [message]
    end
  end

  @doc "The body answering request `msg_id` with `answer`."
  @spec result(integer(), answer()) :: [iodata(), ...]
  def result(msg_id, answer), do: [<<@rpc_result::little-32, msg_id::little-64>>, encode(answer)]

  @doc """
  The frame carrying `body` in the session of `request` (a decrypted client message), and the
  message id it used: server ids are odd (`4k + 1`) and increase from `last_id`.
  """
  @spec frame(Telixir.MTProto.AuthKey.t(), EncryptedMessage.t(), iodata(), non_neg_integer()) ::
          {iodata(), pos_integer()}
  def frame(key, request, body, last_id) do
    base = MsgId.next(last_id, 0)
    header = %{salt: request.salt, session_id: request.session_id, msg_id: base + 1, seq_no: 1}
    packet = EncryptedMessage.encrypt(key, header, body, :server)
    {Intermediate.frame(packet), base}
  end

  defp encode({:error, code, text}),
    do: MTProto.encode(%{_: :rpc_error, error_code: code, error_message: text})

  defp encode(true), do: <<@bool_true::little-32>>

  defp encode(list) when is_list(list),
    do: Binary.encode_vector(list, &Api.encode/1)

  defp encode(object), do: Api.encode(object)
end
