defmodule Telixir.MTProto.FakeServer do
  @moduledoc """
  The server side of the auth key exchange, for offline tests: it answers the bodies
  `Telixir.MTProto.Handshake` sends, undoing RSA_PAD with a test RSA key pair, and checks what the
  client sent on the way.

  `outcome` picks the final answer: `:ok` (dh_gen_ok), `:retry` (dh_gen_retry, then dh_gen_ok
  for the retried attempt) or `:fail` (dh_gen_fail).
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.MTProto.Crypto.RSA
  alias Telixir.MTProto.Handshake
  alias Telixir.MTProto.Handshake.Cipher
  alias Telixir.TL.MTProto

  @p 1_229_739_323
  @q 1_402_015_859

  defstruct [:rsa, :outcome, :nonce, :server_nonce, :new_nonce, :a, :tmp, :auth_key, retries: 0]

  @typedoc "Fake server state."
  @type t :: %__MODULE__{}

  @typedoc "A test RSA key pair."
  @type rsa :: %{public: RSA.t(), d: pos_integer()}

  @doc "A 2048-bit RSA key pair, generated once per test run."
  @spec rsa() :: rsa()
  def rsa do
    case :persistent_term.get({__MODULE__, :rsa}, nil) do
      nil ->
        key = :public_key.generate_key({:rsa, 2048, 65_537})
        {modulus, public_exponent, private_exponent} = {elem(key, 2), elem(key, 3), elem(key, 4)}
        pair = %{public: RSA.new(modulus, public_exponent), d: private_exponent}
        :persistent_term.put({__MODULE__, :rsa}, pair)
        pair

      pair ->
        pair
    end
  end

  @doc "A fresh server."
  @spec new(:ok | :retry | :fail) :: t()
  def new(outcome \\ :ok), do: %__MODULE__{rsa: rsa(), outcome: outcome}

  @doc "Answers one client body."
  @spec answer(t(), iodata()) :: {t(), binary()}
  def answer(server, body) do
    body
    |> IO.iodata_to_binary()
    |> MTProto.decode!()
    |> reply(server)
  end

  @doc "Runs a whole exchange between `Telixir.MTProto.Handshake` and this server."
  @spec run(t(), keyword()) :: Handshake.step_result()
  def run(server, opts) do
    options = Keyword.put_new(opts, :rsa_keys, [server.rsa.public])
    {state, body} = Handshake.start(options)
    loop(server, state, body)
  end

  @doc "Undoes RSA_PAD: returns the 192 padded bytes."
  @spec unpad_raw(binary(), rsa()) :: binary()
  def unpad_raw(encrypted, %{public: public, d: d}) do
    <<temp_key_xor::binary-32, aes_encrypted::binary-224>> =
      encrypted
      |> :crypto.mod_pow(d, public.n)
      |> RSA.left_pad()

    aes_hash = :crypto.hash(:sha256, aes_encrypted)
    temp_key = :crypto.exor(temp_key_xor, aes_hash)
    <<reversed::binary-192, hash::binary-32>> = IGE.decrypt(aes_encrypted, temp_key, <<0::256>>)
    padded = reverse(reversed)
    true = :crypto.hash(:sha256, temp_key <> padded) == hash
    padded
  end

  @doc "Undoes RSA_PAD and decodes the TL object inside."
  @spec unpad(binary(), rsa()) :: map()
  def unpad(encrypted, rsa) do
    padded = unpad_raw(encrypted, rsa)
    {:ok, inner, _padding} = MTProto.decode_prefix(padded)
    inner
  end

  defp loop(server, state, body) do
    {next_server, answer} = answer(server, body)

    case Handshake.handle(state, answer) do
      {:send, next_state, next_body} -> loop(next_server, next_state, next_body)
      done -> done
    end
  end

  defp reply(%{_: :req_pq_multi, nonce: nonce}, server) do
    server_nonce = :crypto.strong_rand_bytes(16)

    answer = %{
      _: :resPQ,
      nonce: nonce,
      server_nonce: server_nonce,
      pq: :binary.encode_unsigned(@p * @q),
      server_public_key_fingerprints: [12_345, server.rsa.public.fingerprint]
    }

    {%{server | nonce: nonce, server_nonce: server_nonce}, encode(answer)}
  end

  defp reply(%{_: :req_DH_params} = request, server) do
    true = request.p == :binary.encode_unsigned(@p) and request.q == :binary.encode_unsigned(@q)
    true = request.public_key_fingerprint == server.rsa.public.fingerprint
    inner = unpad(request.encrypted_data, server.rsa)
    true = {inner.nonce, inner.server_nonce} == {server.nonce, server.server_nonce}

    a =
      256
      |> :crypto.strong_rand_bytes()
      |> :binary.decode_unsigned()

    tmp = Cipher.keys(server.server_nonce, inner.new_nonce)
    next = %{server | new_nonce: inner.new_nonce, a: a, tmp: tmp}

    answer = %{
      _: :server_DH_params_ok,
      nonce: server.nonce,
      server_nonce: server.server_nonce,
      encrypted_answer: dh_answer(next)
    }

    {next, encode(answer)}
  end

  defp reply(%{_: :set_client_DH_params} = request, server) do
    {:ok, inner} = Cipher.open(request.encrypted_data, server.tmp)
    expected_retry = if server.retries == 0, do: 0, else: retry_id(server.auth_key)
    true = inner.retry_id == expected_retry
    auth_key = shared_key(inner.g_b, server.a)
    {next, name, number} = final(%{server | auth_key: auth_key})
    nonce_hash = AuthKey.new_nonce_hash(auth_key, server.new_nonce, number)
    field = String.to_existing_atom("new_nonce_hash#{number}")

    answer = %{
      :_ => name,
      :nonce => server.nonce,
      :server_nonce => server.server_nonce,
      field => nonce_hash
    }

    {next, encode(answer)}
  end

  defp shared_key(g_b, a) do
    g_b
    |> :binary.decode_unsigned()
    |> DH.power(a, DH.known_prime())
    |> :binary.encode_unsigned()
    |> RSA.left_pad()
    |> AuthKey.new()
  end

  defp final(%{outcome: :retry, retries: 0} = server),
    do: {%{server | retries: 1}, :dh_gen_retry, 2}

  defp final(%{outcome: :fail} = server), do: {server, :dh_gen_fail, 3}
  defp final(server), do: {server, :dh_gen_ok, 1}

  defp retry_id(auth_key) do
    <<id::little-signed-64>> = auth_key.aux_hash
    id
  end

  defp dh_answer(server) do
    prime = DH.known_prime()
    g_a = DH.power(3, server.a, prime)

    answer = %{
      _: :server_DH_inner_data,
      nonce: server.nonce,
      server_nonce: server.server_nonce,
      g: 3,
      dh_prime: :binary.encode_unsigned(prime),
      g_a: :binary.encode_unsigned(g_a),
      server_time: System.os_time(:second) + 5
    }

    answer
    |> MTProto.encode()
    |> Cipher.seal(server.tmp, &:crypto.strong_rand_bytes/1)
  end

  defp reverse(bytes) do
    bits = bit_size(bytes)
    <<value::size(^bits)-little>> = bytes
    <<value::size(bits)-big>>
  end

  defp encode(object) do
    object
    |> MTProto.encode()
    |> IO.iodata_to_binary()
  end
end
