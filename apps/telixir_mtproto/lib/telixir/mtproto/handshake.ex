defmodule Telixir.MTProto.Handshake do
  @moduledoc """
  Creates an authorization key with a DC ([spec](https://core.telegram.org/mtproto/auth_key)),
  as a pure state machine with no I/O.

  `start/1` returns the first TL body to send. Each body the server answers with goes to
  `handle/2`, which returns the next body to send, the result, or an error.
  `Telixir.MTProto.Handshake.Connection` drives it over TCP; the session process will drive it over
  its own connection.

      1. req_pq_multi         ->  resPQ                 (factorise pq, pick an RSA key)
      2. req_DH_params        ->  server_DH_params_ok   (RSA_PAD p_q_inner_data_dc)
      3. set_client_DH_params ->  dh_gen_ok             (check g, dh_prime and g_a, send g_b)

  Every security check of the spec is applied: nonces, the SHA1 of the encrypted answer,
  `dh_prime` (a 2048-bit safe prime), `g`, the ranges of `g_a` and `g_b`, and
  `new_nonce_hash`. A `dh_gen_retry` is answered with a new `b`.
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.Crypto.PQ
  alias Telixir.MTProto.Crypto.RSA
  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Handshake.Cipher
  alias Telixir.TL.MTProto

  @test_dc_offset 10_000

  @derive {Inspect, only: [:dc, :step]}
  @enforce_keys [:dc, :keys, :random, :now, :nonce]
  defstruct [
    :dc,
    :keys,
    :random,
    :now,
    :nonce,
    :server_nonce,
    :new_nonce,
    :tmp,
    :g,
    :prime,
    :g_a,
    :auth_key,
    step: :res_pq,
    retry_id: 0,
    time_offset: 0
  ]

  @typedoc "Exchange state. Holds secrets; `inspect/1` shows only the DC and the step."
  @type t :: %__MODULE__{}

  @typedoc """
  The outcome: the key, the first server salt (8 bytes, as sent in message headers), and the
  server's clock minus ours in seconds (for message ids).
  """
  @type result :: %{auth_key: AuthKey.t(), server_salt: <<_::64>>, time_offset: integer()}

  @typedoc """
  Options for `start/1`:

    * `:dc` - DC id (required)
    * `:test` - a test DC (default `false`)
    * `:media` - a media-only DC (default `false`)
    * `:rsa_keys` - server keys to accept (default `Telixir.MTProto.Crypto.RSA.keys/0`)
    * `:random` - random bytes source (default `:crypto.strong_rand_bytes/1`)
    * `:now` - Unix time in seconds (default `System.os_time(:second)`)
  """
  @type option ::
          {:dc, pos_integer()}
          | {:test, boolean()}
          | {:media, boolean()}
          | {:rsa_keys, [RSA.t()]}
          | {:random, RSA.random()}
          | {:now, (-> integer())}

  @typedoc "What `handle/2` asks for next."
  @type step_result :: {:send, t(), iodata()} | {:ok, result()} | {:error, Error.t()}

  @doc "Starts an exchange. Returns the state and the `req_pq_multi` body to send."
  @spec start([option()]) :: {t(), iodata()}
  def start(opts) do
    random = Keyword.get(opts, :random, &:crypto.strong_rand_bytes/1)

    state = %__MODULE__{
      dc: dc_number(opts),
      keys: Keyword.get(opts, :rsa_keys, RSA.keys()),
      random: random,
      now: Keyword.get(opts, :now, fn -> System.os_time(:second) end),
      nonce: random.(16)
    }

    {state, MTProto.encode(%{_: :req_pq_multi, nonce: state.nonce})}
  end

  @doc "Handles one answer body from the server."
  @spec handle(t(), binary()) :: step_result()
  def handle(%__MODULE__{} = state, body) do
    case MTProto.decode(body) do
      {:ok, answer} -> step(state.step, answer, state)
      {:error, error} -> {:error, Error.new({:decode, error.reason})}
    end
  end

  defp dc_number(opts) do
    id = Keyword.fetch!(opts, :dc)
    numbered = if Keyword.get(opts, :test, false), do: id + @test_dc_offset, else: id
    if Keyword.get(opts, :media, false), do: -numbered, else: numbered
  end

  defp random_integer(random, size) do
    size
    |> random.()
    |> :binary.decode_unsigned()
  end

  defp step(:res_pq, %{_: :resPQ, nonce: nonce} = res_pq, %{nonce: nonce} = state) do
    with {:ok, key} <- rsa_key(state.keys, res_pq),
         {:ok, factors} <- factorize(res_pq.pq) do
      request_dh_params(res_pq, key, factors, state)
    end
  end

  defp step(:dh_params, %{_: :server_DH_params_ok} = answer, state) do
    with :ok <- same_nonces(answer, state),
         {:ok, inner} <- decrypt_answer(answer.encrypted_answer, state),
         :ok <- same_nonces(inner, state),
         {:ok, state} <- accept_dh(inner, state) do
      send_client_dh(state)
    end
  end

  defp step(:dh_gen, %{_: :dh_gen_ok} = answer, state) do
    with :ok <- same_nonces(answer, state),
         :ok <- check_nonce_hash(answer.new_nonce_hash1, state, 1) do
      {:ok, %{auth_key: state.auth_key, server_salt: salt(state), time_offset: state.time_offset}}
    end
  end

  defp step(:dh_gen, %{_: :dh_gen_retry} = answer, state) do
    with :ok <- same_nonces(answer, state),
         :ok <- check_nonce_hash(answer.new_nonce_hash2, state, 2) do
      <<retry_id::little-signed-64>> = state.auth_key.aux_hash
      send_client_dh(%{state | retry_id: retry_id})
    end
  end

  defp step(:dh_gen, %{_: :dh_gen_fail} = answer, state) do
    with :ok <- same_nonces(answer, state),
         :ok <- check_nonce_hash(answer.new_nonce_hash3, state, 3) do
      {:error, Error.new(:dh_gen_fail)}
    end
  end

  defp step(:res_pq, %{_: :resPQ}, _state), do: {:error, Error.new(:nonce_mismatch)}
  defp step(_step, %{_: name}, _state), do: {:error, Error.new({:unexpected, name})}
  defp step(_step, _other, _state), do: {:error, Error.new({:unexpected, :bool})}

  defp rsa_key(keys, res_pq) do
    case RSA.select(keys, res_pq.server_public_key_fingerprints) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, Error.new(:no_known_rsa_key)}
    end
  end

  # pq comes before any key, unauthenticated: a product of two primes below 2^32 (spec), so at
  # most 8 bytes, and it must factor (PQ bounds the work).
  defp factorize(pq) when byte_size(pq) <= 8 do
    value = :binary.decode_unsigned(pq)

    case PQ.factorize(value) do
      {:ok, factors} -> {:ok, factors}
      :error -> {:error, Error.new(:bad_pq)}
    end
  end

  defp factorize(_pq), do: {:error, Error.new(:bad_pq)}

  defp request_dh_params(res_pq, key, {p, q}, state) do
    new_nonce = state.random.(32)
    p_bytes = :binary.encode_unsigned(p)
    q_bytes = :binary.encode_unsigned(q)

    inner = %{
      _: :p_q_inner_data_dc,
      pq: res_pq.pq,
      p: p_bytes,
      q: q_bytes,
      nonce: state.nonce,
      server_nonce: res_pq.server_nonce,
      new_nonce: new_nonce,
      dc: state.dc
    }

    encrypted =
      inner
      |> MTProto.encode()
      |> RSA.encrypt_pad(key, state.random)

    request = %{
      _: :req_DH_params,
      nonce: state.nonce,
      server_nonce: res_pq.server_nonce,
      p: p_bytes,
      q: q_bytes,
      public_key_fingerprint: key.fingerprint,
      encrypted_data: encrypted
    }

    next = %{
      state
      | step: :dh_params,
        server_nonce: res_pq.server_nonce,
        new_nonce: new_nonce,
        tmp: Cipher.keys(res_pq.server_nonce, new_nonce)
    }

    {:send, next, MTProto.encode(request)}
  end

  defp decrypt_answer(encrypted, state) do
    case Cipher.open(encrypted, state.tmp) do
      {:ok, inner} -> expect(inner, :server_DH_inner_data)
      :error -> {:error, Error.new(:answer_hash_mismatch)}
    end
  end

  defp expect(%{_: name} = object, name), do: {:ok, object}
  defp expect(%{_: other}, _name), do: {:error, Error.new({:unexpected, other})}

  defp accept_dh(inner, state) do
    prime = :binary.decode_unsigned(inner.dh_prime)
    g_a = :binary.decode_unsigned(inner.g_a)

    with :ok <- DH.check_params(inner.g, prime),
         :ok <- DH.check_public(g_a, prime) do
      offset = inner.server_time - state.now.()
      {:ok, %{state | g: inner.g, prime: prime, g_a: g_a, time_offset: offset}}
    else
      {:error, check} -> {:error, Error.new({:bad_dh, check})}
    end
  end

  defp send_client_dh(state) do
    b = random_integer(state.random, 256)
    g_b = DH.power(state.g, b, state.prime)

    case DH.check_public(g_b, state.prime) do
      :ok -> client_dh_request(state, b, g_b)
      {:error, check} -> {:error, Error.new({:bad_dh, check})}
    end
  end

  defp client_dh_request(state, b, g_b) do
    auth_key =
      state.g_a
      |> DH.power(b, state.prime)
      |> :binary.encode_unsigned()
      |> RSA.left_pad()
      |> AuthKey.new()

    inner = %{
      _: :client_DH_inner_data,
      nonce: state.nonce,
      server_nonce: state.server_nonce,
      retry_id: state.retry_id,
      g_b: :binary.encode_unsigned(g_b)
    }

    encrypted =
      inner
      |> MTProto.encode()
      |> Cipher.seal(state.tmp, state.random)

    request = %{
      _: :set_client_DH_params,
      nonce: state.nonce,
      server_nonce: state.server_nonce,
      encrypted_data: encrypted
    }

    {:send, %{state | step: :dh_gen, auth_key: auth_key}, MTProto.encode(request)}
  end

  defp same_nonces(%{nonce: nonce, server_nonce: server_nonce}, %{
         nonce: nonce,
         server_nonce: server_nonce
       }),
       do: :ok

  defp same_nonces(_answer, _state), do: {:error, Error.new(:nonce_mismatch)}

  defp check_nonce_hash(hash, state, number) do
    expected = AuthKey.new_nonce_hash(state.auth_key, state.new_nonce, number)

    if :crypto.hash_equals(expected, hash),
      do: :ok,
      else: {:error, Error.new(:new_nonce_hash_mismatch)}
  end

  defp salt(%{
         new_nonce: <<new::binary-8, _rest::binary>>,
         server_nonce: <<server::binary-8, _tail::binary>>
       }),
       do: :crypto.exor(new, server)
end
