defmodule Telixir.MTProto.Crypto.SRP do
  @moduledoc """
  Two-step verification (2FA) passwords: the SRP proof Telegram asks for in
  `auth.checkPassword`, and the verifier stored when a password is set
  ([spec](https://core.telegram.org/api/srp)). The password itself never leaves the client.

  Algorithm `passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow`:

      SH(data, salt) = SHA256(salt + data + salt)
      PH1 = SH(SH(password, salt1), salt2)
      x   = SH(PBKDF2-HMAC-SHA512(PH1, salt1, 100000), salt2)
      v   = g^x mod p                                   (the verifier)
      k   = H(p + g),  u = H(A + B),  A = g^a mod p     (a random)
      S   = (B - k*v)^(a + u*x) mod p
      M1  = H(H(p) xor H(g) + H(salt1) + H(salt2) + A + B + H(S))

  Numbers are hashed as 256-byte big-endian values. `p`, `g`, `B` and `A` get the same safety
  checks as the auth key exchange (`Telixir.MTProto.Crypto.DH`): a safe 2048-bit prime, a generator
  that fits it, and public values at least 2^1984 away from 0 and from `p`. The parameters of
  a new password are checked the same way before its verifier is made.
  """

  alias Telixir.MTProto.Crypto.DH

  @iterations 100_000
  @size 256

  @typedoc "The server's parameters, from `account.password`."
  @type params :: %{
          salt1: binary(),
          salt2: binary(),
          g: pos_integer(),
          p: binary(),
          srp_b: binary(),
          srp_id: integer()
        }

  @typedoc "The proof for `inputCheckPasswordSRP`."
  @type proof :: %{srp_id: integer(), a: <<_::2048>>, m1: <<_::256>>}

  @doc """
  The proof that we know `password`. `random` supplies the 256 bytes of `a` (tests pass fixed
  bytes to compare with other implementations).

  Returns `{:error, check}` when the server's numbers fail a safety check.
  """
  @spec proof(params(), String.t(), (pos_integer() -> binary())) ::
          {:ok, proof()} | {:error, atom()}
  def proof(params, password, random \\ &:crypto.strong_rand_bytes/1) do
    p = :binary.decode_unsigned(params.p)
    b = :binary.decode_unsigned(params.srp_b)

    with :ok <- DH.check_params(params.g, p),
         :ok <- check_b(b, p) do
      numbers = %{p: p, b: b, x: x(password, params), a: number(random.(@size))}
      proof_for(params, numbers)
    end
  end

  @doc """
  The verifier `v = g^x mod p` (256 bytes) for setting `password`, with the salts of the new
  algorithm. Callers first extend `salt1` with 32 random bytes, as the spec requires.

  Returns `{:error, check}` when `g` and `p` fail the safety checks: a verifier made with
  them could be broken by whoever chose them.
  """
  @spec verifier(String.t(), binary(), binary(), pos_integer(), binary()) ::
          {:ok, <<_::2048>>} | {:error, atom()}
  def verifier(password, salt1, salt2, g, p_bytes) do
    p = number(p_bytes)

    with :ok <- DH.check_params(g, p) do
      x = x(password, %{salt1: salt1, salt2: salt2})
      v = DH.power(g, x, p)
      {:ok, pad(v)}
    end
  end

  @doc "`x` as bytes: the salted, PBKDF2-stretched password hash."
  @spec password_hash(String.t(), binary(), binary()) :: <<_::256>>
  def password_hash(password, salt1, salt2) do
    first =
      password
      |> salted(salt1)
      |> salted(salt2)

    :sha512
    |> :crypto.pbkdf2_hmac(first, salt1, @iterations, 64)
    |> salted(salt2)
  end

  defp proof_for(params, %{p: p, b: b, x: x, a: a}) do
    a_public = DH.power(params.g, a, p)
    t = t(params.g, p, b, x)

    with :ok <- DH.check_public(a_public, p),
         :ok <- DH.check_public(t, p),
         {:ok, u} <- u(a_public, b) do
      shared = DH.power(t, a + u * x, p)
      m1 = m1(params, %{p: p, a_public: a_public, b: b, shared: shared})
      {:ok, %{srp_id: params.srp_id, a: pad(a_public), m1: m1}}
    end
  end

  # u = H(A + B), which must not be 0.
  defp u(a_public, b) do
    case number(hash(pad(a_public), pad(b))) do
      0 -> {:error, :u_zero}
      u -> {:ok, u}
    end
  end

  # M1 = H(H(p) xor H(g) + H(salt1) + H(salt2) + A + B + H(S))
  defp m1(params, %{p: p, a_public: a_public, b: b, shared: shared}) do
    p_hash = hash_number(p)
    p_xor_g = :crypto.exor(p_hash, hash_number(params.g))
    salts = [hash(params.salt1), hash(params.salt2)]
    :crypto.hash(:sha256, [p_xor_g, salts, pad(a_public), pad(b), hash_number(shared)])
  end

  # t = (B - k*v) mod p, with v = g^x mod p and k = H(p + g).
  defp t(g, p, b, x) do
    k = number(hash(pad(p), pad(g)))
    v = DH.power(g, x, p)
    Integer.mod(b - rem(k * v, p), p)
  end

  defp hash_number(number) do
    number
    |> pad()
    |> hash()
  end

  defp x(password, params) do
    password
    |> password_hash(params.salt1, params.salt2)
    |> number()
  end

  # B = k*v + g^b mod p: a public value, with the key exchange's bounds.
  defp check_b(b, p) do
    case DH.check_public(b, p) do
      :ok -> :ok
      {:error, _check} -> {:error, :srp_b}
    end
  end

  defp salted(data, salt), do: :crypto.hash(:sha256, [salt, data, salt])
  defp hash(data), do: :crypto.hash(:sha256, data)
  defp hash(first, second), do: :crypto.hash(:sha256, [first, second])
  defp number(bytes), do: :binary.decode_unsigned(bytes)

  defp pad(number) when is_integer(number), do: <<number::size(@size)-unit(8)>>
end
