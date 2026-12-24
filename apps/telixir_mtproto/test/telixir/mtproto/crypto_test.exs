defmodule Telixir.MTProto.CryptoTest do
  use ExUnit.Case, async: true

  doctest_file("README.md")
  use ExUnitProperties

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.MTProto.Crypto.Padding
  alias Telixir.MTProto.Crypto.PQ
  alias Telixir.MTProto.Crypto.RSA
  alias Telixir.MTProto.Crypto.SRP
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.Handshake.Cipher
  alias Telixir.MTProto.Vectors

  doctest Telixir.MTProto.AuthKey
  doctest Telixir.MTProto.Crypto.IGE
  doctest Telixir.MTProto.Crypto.Padding
  doctest Telixir.MTProto.Crypto.PQ
  doctest Telixir.MTProto.Crypto.RSA

  describe "reference vectors (Telethon, checked against mtcute)" do
    test "AES-256-IGE" do
      for [key, iv, plain, cipher] <- Vectors.read("ige") do
        assert IGE.encrypt(plain, key, iv) == cipher
        assert IGE.decrypt(cipher, key, iv) == plain
      end
    end

    test "temporary AES key and IV from the nonces" do
      for [server_nonce, new_nonce, key, iv] <- Vectors.read("tmp_aes") do
        assert Cipher.keys(server_nonce, new_nonce) == {key, iv}
      end
    end

    test "pq factorisation" do
      for [pq, p, q] <- Vectors.read("pq") do
        pq_value = :binary.decode_unsigned(pq)
        factors = {:binary.decode_unsigned(p), :binary.decode_unsigned(q)}
        assert PQ.factorize(pq_value) == {:ok, factors}
      end
    end

    test "auth key id, aux hash and new_nonce hashes" do
      for [key, id, aux_hash, new_nonce | hashes] <- Vectors.read("auth_key") do
        auth_key = AuthKey.new(key)
        assert {auth_key.id, auth_key.aux_hash} == {id, aux_hash}

        for {hash, number} <- Enum.with_index(hashes, 1) do
          assert AuthKey.new_nonce_hash(auth_key, new_nonce, number) == hash
        end
      end
    end
  end

  describe "IGE" do
    property "decrypt undoes encrypt" do
      check all blocks <- integer(0..20),
                data <- binary(length: blocks * 16),
                key <- binary(length: 32),
                iv <- binary(length: 32) do
        encrypted = IGE.encrypt(data, key, iv)
        assert IGE.decrypt(encrypted, key, iv) == data
      end
    end

    # Encryption runs as one CBC call, so it's checked against the definition itself.
    property "encrypt and decrypt match the block-by-block definition" do
      check all blocks <- integer(0..80),
                data <- binary(length: blocks * 16),
                key <- binary(length: 32),
                iv <- binary(length: 32) do
        encrypted = reference_ige(data, key, iv, true)
        assert IGE.encrypt(data, key, iv) == encrypted
        assert IGE.decrypt(encrypted, key, iv) == reference_ige(encrypted, key, iv, false)
      end
    end

    test "a 512 KiB upload part matches the block-by-block definition" do
      data = :crypto.strong_rand_bytes(512 * 1024)
      key = :crypto.strong_rand_bytes(32)
      iv = :crypto.strong_rand_bytes(32)
      encrypted = IGE.encrypt(data, key, iv)

      assert encrypted == reference_ige(data, key, iv, true)
      assert IGE.decrypt(encrypted, key, iv) == data
    end

    # Encryption runs in 16 KiB chunks: sizes on and around the chunk boundaries.
    test "sizes around the chunk boundaries, joined and as iodata" do
      key = :crypto.strong_rand_bytes(32)
      iv = :crypto.strong_rand_bytes(32)

      for size <- [16, 32, 16_368, 16_384, 16_400, 32_752, 32_768, 32_784, 49_168] do
        data = :crypto.strong_rand_bytes(size)
        expected = reference_ige(data, key, iv, true)
        chunks = IGE.encrypt_iodata(data, key, iv)

        assert IO.iodata_to_binary(chunks) == expected, "size #{size}"
        assert length(chunks) == div(size + 16_383, 16_384)
        assert IGE.encrypt(data, key, iv) == expected
        assert IGE.decrypt(expected, key, iv) == data
      end

      assert IGE.encrypt_iodata(<<>>, key, iv) == [<<>>]
    end

    test "refuses data that isn't whole blocks" do
      assert_raise FunctionClauseError, fn -> IGE.encrypt("short", <<0::256>>, <<0::256>>) end
    end
  end

  describe "Padding" do
    test "hands out every buffered byte once, across refills" do
      # 256-byte batches: 300 draws of 27 cross many refills, and 256 is a whole batch.
      draws = for count <- [0, 256 | List.duplicate(27, 300)], do: Padding.bytes(count)

      assert Enum.map(draws, &byte_size/1) == [0, 256 | List.duplicate(27, 300)]
      # Random 27-byte strings repeat only if bytes were handed out twice.
      [_empty, _batch | small] = draws
      assert length(Enum.uniq(small)) == 300
    end

    test "each process has its own buffer" do
      here = Padding.bytes(64)
      task = Task.async(fn -> Padding.bytes(64) end)
      there = Task.await(task)
      assert here != there
    end

    test "counts above the batch size come straight from the CSPRNG" do
      assert byte_size(Padding.bytes(300)) == 300
    end
  end

  describe "PQ" do
    test "even numbers and small products" do
      assert PQ.factorize(2 * 1_000_003) == {:ok, {2, 1_000_003}}
      assert PQ.factorize(15) == {:ok, {3, 5}}
      assert PQ.factorize(25) == {:ok, {5, 5}}
    end

    test "a pq that isn't a product to factor is refused, quickly" do
      # 2^64 - 59 is prime: rho would never finish on it.
      for pq <- [0, 3, 2_147_483_647, 0xFFFFFFFFFFFFFFC5, 0x1_0000_0000_0000_0000, -15] do
        assert PQ.factorize(pq) == :error
      end

      # Squares of large primes and products with a small factor still factor.
      assert PQ.factorize(4_294_967_291 * 4_294_967_291) == {:ok, {4_294_967_291, 4_294_967_291}}
      # Products rho needs a third c (or more) for: the first tries end in gcd = n.
      for pq <- [1681, 2461, 5371, 6179, 9617, 17_141, 18_769, 42_319, 51_409, 68_921] do
        assert {:ok, {p, q}} = PQ.factorize(pq)
        assert p * q == pq and p > 1
      end

      # Every odd composite up to 20,000.
      for pq <- 9..20_000//2, not prime?(pq) do
        assert {:ok, {p, q}} = PQ.factorize(pq), "#{pq}"
        assert p * q == pq and p > 1
      end

      # 2^61 - 1 is prime.
      assert PQ.factorize(3 * 2_305_843_009_213_693_951) == {:ok, {3, 2_305_843_009_213_693_951}}
    end
  end

  describe "RSA" do
    test "the built-in keys are the ones Telegram's DCs offer" do
      fingerprints = for key <- RSA.keys(), do: Base.encode16(<<key.fingerprint::64>>)
      assert fingerprints == ["D09D1D85DE64FD85", "B25898DF208D2603"]
    end

    test "select/2 picks a key the server offered" do
      [production, test] = RSA.keys()
      assert RSA.select(RSA.keys(), [1, test.fingerprint]) == {:ok, test}
      assert RSA.select([production], [test.fingerprint]) == :error
    end

    test "RSA_PAD output decrypts back to the data" do
      rsa = FakeServer.rsa()
      data = :crypto.strong_rand_bytes(144)
      encrypted = RSA.encrypt_pad(data, rsa.public)
      assert byte_size(encrypted) == 256
      padded = FakeServer.unpad_raw(encrypted, rsa)
      assert binary_part(padded, 0, 144) == data
    end

    test "RSA_PAD draws a new temporary key until the result is below the modulus" do
      # One key in 1,024 is below this modulus. Seeded, so every run makes the same tries.
      %{public: public} = FakeServer.rsa()
      small = %{public | n: Integer.pow(2, 2038) - 1}
      seed = :rand.seed_s(:exsss, 1)
      {:ok, source} = Agent.start_link(fn -> {0, seed} end)

      random = fn size ->
        Agent.get_and_update(source, fn {calls, state} ->
          {bytes, next} = :rand.bytes_s(size, state)
          {bytes, {calls + 1, next}}
        end)
      end

      encrypted = RSA.encrypt_pad("data", small, random)
      assert byte_size(encrypted) == 256
      assert :binary.decode_unsigned(encrypted) < small.n
      # The padding, then more than one key.
      assert Agent.get(source, &elem(&1, 0)) > 2
    end

    test "from_pem/1 reads PKCS#1 and SubjectPublicKeyInfo keys, with their fingerprints" do
      [production, _test] = RSA.keys()
      record = {:RSAPublicKey, production.n, production.e}
      pkcs1 = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPublicKey, record)])
      spki = :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, record)])

      assert pkcs1 =~ "BEGIN RSA PUBLIC KEY"
      assert RSA.from_pem(pkcs1) == {:ok, production}
      assert RSA.from_pem(spki) == {:ok, production}
    end

    test "from_pem/1 refuses what isn't one public RSA key" do
      [production, test] = RSA.keys()
      pem = &:public_key.pem_encode([:public_key.pem_entry_encode(:RSAPublicKey, &1)])
      two = pem.({:RSAPublicKey, production.n, 65_537}) <> pem.({:RSAPublicKey, test.n, 65_537})
      private = :public_key.generate_key({:rsa, 1024, 65_537})

      private_pem =
        :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, private)])

      ec = :public_key.generate_key({:namedCurve, :secp256r1})
      ec_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, ec)])

      broken =
        "-----BEGIN RSA PUBLIC KEY-----\n" <>
          Base.encode64("not DER") <> "\n-----END RSA PUBLIC KEY-----\n"

      for bad <- ["", "not a key", two, private_pem, ec_pem, broken] do
        assert RSA.from_pem(bad) == :error
      end
    end

    test "data over 144 bytes is refused" do
      [key | _test] = RSA.keys()
      too_long = :binary.copy("x", 145)
      assert_raise CaseClauseError, fn -> RSA.encrypt_pad(too_long, key) end
    end
  end

  describe "SRP (2FA passwords)" do
    test "proof and verifier match Telethon and mtcute" do
      vectors = Vectors.read("srp")
      assert length(vectors) == 3

      for [password, salt1, salt2, <<g::32>>, p, srp_b, <<srp_id::64>> | outputs] <- vectors do
        [a, a_public, m1, verifier] = outputs
        params = %{salt1: salt1, salt2: salt2, g: g, p: p, srp_b: srp_b, srp_id: srp_id}

        assert SRP.proof(params, password, fn 256 -> a end) ==
                 {:ok, %{srp_id: srp_id, a: a_public, m1: m1}}

        assert SRP.verifier(password, salt1, salt2, g, p) == {:ok, verifier}
      end
    end

    test "refuses unsafe server numbers" do
      [[password, salt1, salt2, <<g::32>>, p, srp_b, <<srp_id::64>> | _rest] | _more] =
        Vectors.read("srp")

      params = %{salt1: salt1, salt2: salt2, g: g, p: p, srp_b: srp_b, srp_id: srp_id}
      assert SRP.proof(%{params | srp_b: <<0>>}, password) == {:error, :srp_b}
      assert SRP.proof(%{params | srp_b: p}, password) == {:error, :srp_b}
      # 1 and p - 1 are in 0 < B < p, but not safe public values.
      prime = :binary.decode_unsigned(p)
      assert SRP.proof(%{params | srp_b: <<1>>}, password) == {:error, :srp_b}
      p_minus_one = :binary.encode_unsigned(prime - 1)
      assert SRP.proof(%{params | srp_b: p_minus_one}, password) == {:error, :srp_b}
      assert SRP.proof(%{params | g: 2}, password) == {:error, :generator}
      assert SRP.proof(params, password, fn 256 -> <<0::2048>> end) == {:error, :public_value}
      assert {:ok, %{srp_id: ^srp_id}} = SRP.proof(params, password)
    end

    test "refuses a B that looks safe but leaves an unsafe base for the shared secret" do
      [[password, salt1, salt2, <<g::32>>, p, _srp_b, <<srp_id::64>> | _rest] | _more] =
        Vectors.read("srp")

      prime = :binary.decode_unsigned(p)
      <<x::256>> = SRP.password_hash(password, salt1, salt2)
      <<k::256>> = :crypto.hash(:sha256, <<prime::2048, g::2048>>)
      # B = k * v + 1, so B - k * v is 1, and so is the secret, whatever our a is.
      b = Integer.mod(k * DH.power(g, x, prime) + 1, prime)
      assert DH.check_public(b, prime) == :ok

      params = %{salt1: salt1, salt2: salt2, g: g, p: p, srp_b: <<b::2048>>, srp_id: srp_id}
      assert SRP.proof(params, password) == {:error, :public_value}
    end

    test "a new password's parameters are checked before its verifier is made" do
      [[password, salt1, salt2, <<g::32>>, p | _rest] | _more] = Vectors.read("srp")

      assert {:ok, <<_v::2048>>} = SRP.verifier(password, salt1, salt2, g, p)
      assert SRP.verifier(password, salt1, salt2, 2, p) == {:error, :generator}
      not_prime = :binary.copy(<<255>>, 256)
      assert {:error, _check} = SRP.verifier(password, salt1, salt2, g, not_prime)
    end
  end

  describe "DH checks" do
    test "Telegram's prime is a safe prime and g = 3 fits it" do
      prime = DH.known_prime()
      assert DH.safe_prime?(prime)
      assert DH.check_params(3, prime) == :ok
    end

    test "unknown primes are tested, not trusted" do
      assert DH.check_params(4, DH.known_prime() + 2) == {:error, :not_safe_prime}
      assert DH.check_params(3, 7) == {:error, :prime_size}
      assert DH.check_params(9, DH.known_prime()) == {:error, :generator}
      refute DH.safe_prime?(1)
      refute DH.safe_prime?(9)
      # A prime p whose (p - 1) / 2 isn't one.
      refute DH.safe_prime?(13)
      assert DH.safe_prime?(23)
    end

    test "every generator rule of the spec" do
      assert DH.check_params(2, DH.known_prime()) == {:error, :generator}
      assert DH.check_params(4, DH.known_prime()) == :ok

      # p mod n for which g is allowed. The rule is checked before the prime itself, so any
      # 2048-bit number that isn't a safe prime shows it.
      for {g, n, allowed} <- [
            {2, 8, [7]},
            {3, 3, [2]},
            {5, 5, [1, 4]},
            {6, 24, [19, 23]},
            {7, 7, [3, 5, 6]}
          ],
          rest <- 0..(n - 1) do
        base = Integer.pow(2, 2047)
        number = base + Integer.mod(rest - base, n)
        expected = if rest in allowed, do: :not_safe_prime, else: :generator
        assert DH.check_params(g, number) == {:error, expected}, "g = #{g}, p mod #{n} = #{rest}"
      end
    end

    test "public values must stay 2^1984 away from 0 and the prime" do
      prime = DH.known_prime()
      margin = Bitwise.bsl(1, 1984)
      assert DH.check_public(margin, prime) == :ok
      assert DH.check_public(prime - margin, prime) == :ok
      assert DH.check_public(margin - 1, prime) == {:error, :public_value}
      assert DH.check_public(prime - margin + 1, prime) == {:error, :public_value}
    end
  end

  # AES-256-IGE straight from the definition, one ECB call per block. Both directions are the
  # same chain: out(i) = AES±(in(i) xor out(i-1)) xor in(i-1). Encryption starts from
  # out(0) = y(0), in(0) = x(0); decryption swaps the roles of plaintext and ciphertext.
  defp prime?(n), do: Enum.all?(2..trunc(:math.sqrt(n))//1, &(rem(n, &1) != 0))

  defp reference_ige(data, key, <<y0::binary-16, x0::binary-16>>, true),
    do: reference_blocks(data, key, true, y0, x0, <<>>)

  defp reference_ige(data, key, <<y0::binary-16, x0::binary-16>>, false),
    do: reference_blocks(data, key, false, x0, y0, <<>>)

  defp reference_blocks(<<block::binary-16, rest::binary>>, key, encrypt?, out_prev, in_prev, acc) do
    mixed = :crypto.exor(block, out_prev)
    transformed = :crypto.crypto_one_time(:aes_256_ecb, key, mixed, encrypt?)
    out = :crypto.exor(transformed, in_prev)
    reference_blocks(rest, key, encrypt?, out, block, acc <> out)
  end

  defp reference_blocks(<<>>, _key, _encrypt?, _out_prev, _in_prev, acc), do: acc
end
