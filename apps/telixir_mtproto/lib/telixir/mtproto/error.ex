defmodule Telixir.MTProto.Error do
  @moduledoc """
  A protocol-level failure: a bad server answer, a failed security check, or a transport error.

  `reason` is an atom or a tagged tuple:

    * `:timeout` - the call deadline expired
    * `:overloaded` - the session request limit was reached
    * `:nonce_mismatch` - an answer carried another exchange's nonce
    * `:no_known_rsa_key` - the server offered no RSA key we know
    * `:bad_pq` - the server's `pq` isn't a product of two primes below 2^32
    * `:handshake_timeout` - the auth key exchange didn't finish in time
    * `:answer_hash_mismatch` - a decrypted answer failed its SHA1 check
    * `:new_nonce_hash_mismatch` - `dh_gen_*` carried the wrong `new_nonce_hash`
    * `:dh_gen_fail` - the server refused the key exchange
    * `{:bad_dh, check}` - the server's Diffie-Hellman parameters failed `check`
    * `{:unexpected, name}` - the server answered with the wrong object
    * `{:decode, reason}` - the answer wasn't valid TL (see `Telixir.TL.DecodeError`)
    * `{:transport, code}` - the server closed with a transport error such as `-404`
    * `{:socket, reason}` - the TCP connection failed (`:timeout`, `:closed`, ...)
    * `{:rpc, code, message}` - the server answered a call with an RPC error, such as
      `{:rpc, 420, "FLOOD_WAIT_30"}`
    * `{:bad_msg, code}` - the server rejected the message itself (`bad_msg_notification`)
  """

  defexception [:reason]

  @type reason ::
          :timeout
          | :overloaded
          | :nonce_mismatch
          | :no_known_rsa_key
          | :bad_pq
          | :handshake_timeout
          | :answer_hash_mismatch
          | :new_nonce_hash_mismatch
          | :dh_gen_fail
          | {:bad_dh, atom()}
          | {:unexpected, atom()}
          | {:decode, term()}
          | {:transport, integer()}
          | {:socket, term()}
          | {:rpc, integer(), String.t()}
          | {:bad_msg, integer()}

  @type t :: %__MODULE__{reason: reason()}

  @doc "Builds the error for `reason`."
  @spec new(reason()) :: t()
  def new(reason), do: %__MODULE__{reason: reason}

  @impl Exception
  def message(%__MODULE__{reason: reason}), do: "MTProto error: " <> inspect(reason)
end
