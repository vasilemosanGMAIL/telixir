defmodule Telixir.MTProto.HandshakeTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.DH
  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.MTProto.Crypto.RSA
  alias Telixir.MTProto.Error
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.Handshake
  alias Telixir.MTProto.Handshake.Cipher
  alias Telixir.MTProto.Handshake.Connection
  alias Telixir.MTProto.PlainMessage
  alias Telixir.MTProto.Transport.Intermediate
  alias Telixir.TL.MTProto

  describe "with the fake server" do
    test "creates the same key on both sides" do
      assert {:ok, result} = FakeServer.run(FakeServer.new(), dc: 2, test: true)
      assert %AuthKey{key: <<_key::2048>>} = result.auth_key
      assert byte_size(result.server_salt) == 8
      assert result.time_offset in 4..6
    end

    test "answers dh_gen_retry with a new b and the previous key's aux hash" do
      server = FakeServer.new(:retry)
      assert {:ok, %{auth_key: %AuthKey{}}} = FakeServer.run(server, dc: 2)
    end

    test "reports dh_gen_fail" do
      server = FakeServer.new(:fail)
      assert {:error, %Error{reason: :dh_gen_fail}} = FakeServer.run(server, dc: 2)
    end

    test "sends the DC number the spec wants" do
      for {opts, expected} <- [
            {[dc: 2], 2},
            {[dc: 2, test: true], 10_002},
            {[dc: 4, media: true], -4},
            {[dc: 1, test: true, media: true], -10_001}
          ] do
        assert inner_dc(opts) == expected
      end
    end

    test "inspect hides the secrets" do
      {state, _body} = Handshake.start(dc: 2)
      assert inspect(state) == "#Telixir.MTProto.Handshake<dc: 2, step: :res_pq, ...>"
    end
  end

  describe "refuses bad answers" do
    test "a nonce that isn't ours" do
      {state, _body} = Handshake.start(dc: 2)

      answer = %{
        _: :resPQ,
        nonce: <<0::128>>,
        server_nonce: <<0::128>>,
        pq: "",
        server_public_key_fingerprints: []
      }

      assert error(Handshake.handle(state, encode(answer))) == :nonce_mismatch
    end

    test "a pq that is prime, too long or empty: refused before any work" do
      {state, _body} = Handshake.start(dc: 2)
      [key | _more] = RSA.keys()

      # 2^64 - 59 is prime; 9 bytes is more than two primes below 2^32 can make.
      for pq <- [<<0xFFFFFFFFFFFFFFC5::64>>, <<1, 0::64>>, ""] do
        answer = %{
          _: :resPQ,
          nonce: state.nonce,
          server_nonce: <<0::128>>,
          pq: pq,
          server_public_key_fingerprints: [key.fingerprint]
        }

        assert error(Handshake.handle(state, encode(answer))) == :bad_pq
      end
    end

    test "no known RSA key" do
      {state, body} = Handshake.start(dc: 2)
      {_server, answer} = FakeServer.answer(FakeServer.new(), body)
      assert error(Handshake.handle(state, answer)) == :no_known_rsa_key
    end

    test "the wrong object, a Bool, or bytes that aren't TL" do
      {state, _body} = Handshake.start(dc: 2)

      assert error(Handshake.handle(state, encode(%{_: :pong, msg_id: 1, ping_id: 2}))) ==
               {:unexpected, :pong}

      assert error(Handshake.handle(state, <<0x997275B5::little-32>>)) == {:unexpected, :bool}

      assert error(Handshake.handle(state, <<1, 2, 3, 4>>)) ==
               {:decode, {:unknown_constructor, 0x04030201}}
    end

    test "a tampered or misaligned encrypted answer" do
      {state, answer} = exchange_until(1)
      tampered = update_in(answer.encrypted_answer, &flip_last_byte/1)
      assert error(Handshake.handle(state, encode(tampered))) == :answer_hash_mismatch

      misaligned = %{answer | encrypted_answer: binary_part(answer.encrypted_answer, 0, 100)}
      assert error(Handshake.handle(state, encode(misaligned))) == :answer_hash_mismatch
    end

    test "an encrypted answer too short to hold its hash" do
      {state, answer} = exchange_until(1)

      for size <- [0, 16, 32] do
        short = %{answer | encrypted_answer: :binary.copy(<<7>>, size)}
        assert error(Handshake.handle(state, encode(short))) == :answer_hash_mismatch
      end
    end

    test "DH answers with other nonces" do
      {state, answer} = exchange_until(1)

      assert error(Handshake.handle(state, encode(%{answer | server_nonce: <<0::128>>}))) ==
               :nonce_mismatch
    end

    test "nonces that differ inside the encrypted answer" do
      {state, answer} = exchange_until(1)

      for field <- [:nonce, :server_nonce] do
        changed = reseal(state, answer, &%{&1 | field => <<0::128>>})
        assert error(Handshake.handle(state, encode(changed))) == :nonce_mismatch
      end
    end

    test "an encrypted answer with a whole block of padding or more" do
      {state, answer} = exchange_until(1)
      {key, iv} = state.tmp
      padded = IGE.decrypt(answer.encrypted_answer, key, iv) <> <<0::128>>
      long = %{answer | encrypted_answer: IGE.encrypt(padded, key, iv)}
      assert error(Handshake.handle(state, encode(long))) == :answer_hash_mismatch
    end

    test "unsafe DH numbers, though the server encrypted them itself" do
      {state, answer} = exchange_until(1)
      prime = :binary.encode_unsigned(DH.known_prime())
      almost = :binary.encode_unsigned(DH.known_prime() - 1)

      for {changes, check} <- [
            {%{g: 2}, :generator},
            {%{dh_prime: <<23>>}, :prime_size},
            {%{g: 4, dh_prime: :binary.copy(<<255>>, 256)}, :not_safe_prime},
            {%{g_a: <<1>>}, :public_value},
            {%{g_a: almost}, :public_value},
            {%{g_a: prime}, :public_value}
          ] do
        changed = reseal(state, answer, &Map.merge(&1, changes))
        assert error(Handshake.handle(state, encode(changed))) == {:bad_dh, check}
      end
    end

    test "a dh_gen_retry or dh_gen_fail with the wrong hash" do
      for {outcome, field} <- [retry: :new_nonce_hash2, fail: :new_nonce_hash3] do
        {state, answer} = exchange_until(2, outcome)
        bad_hash = %{answer | field => <<0::128>>}
        assert error(Handshake.handle(state, encode(bad_hash))) == :new_nonce_hash_mismatch
      end
    end

    test "a dh_gen_ok with the wrong hash or nonces" do
      {state, answer} = exchange_until(2)
      bad_hash = %{answer | new_nonce_hash1: <<0::128>>}
      assert error(Handshake.handle(state, encode(bad_hash))) == :new_nonce_hash_mismatch
      bad_nonce = %{answer | nonce: <<0::128>>}
      assert error(Handshake.handle(state, encode(bad_nonce))) == :nonce_mismatch
    end
  end

  describe "over TCP" do
    test "creates a key with a local fake server" do
      {port, _server} = listen(fn socket -> serve(socket, FakeServer.new()) end)
      opts = [dc: 2, test: true, rsa_keys: [FakeServer.rsa().public]]
      assert {:ok, %{auth_key: %AuthKey{}}} = Connection.create({127, 0, 0, 1}, port, opts)
    end

    test "reports transport errors, closed sockets and non-plain packets" do
      replies = [
        <<4::little-32, -404::little-32>>,
        "",
        Intermediate.frame(<<1::64, 0::64, 0::little-32>>),
        # A size of 4 GB, with nothing after it: refused, not waited for.
        <<0xFFFFFFF0::little-32>>
      ]

      results =
        for reply <- replies do
          {port, _server} = listen(fn socket -> reply_once(socket, reply) end)

          {:error, %Error{reason: reason}} =
            Connection.create({127, 0, 0, 1}, port, dc: 2, timeout: 2_000)

          reason
        end

      assert results == [
               {:transport, -404},
               {:socket, :closed},
               {:decode, :not_plain_message},
               {:decode, :packet_too_large}
             ]
    end

    test "an answer of 64 KiB is read; one byte more is refused before it's read" do
      at_limit = <<65_536::little-32, 0::size(65_536 * 8)>>
      over = <<65_537::little-32>>

      results =
        for reply <- [at_limit, over] do
          {port, _server} = listen(fn socket -> reply_once(socket, reply) end)

          {:error, %Error{reason: reason}} =
            Connection.create({127, 0, 0, 1}, port, dc: 2, timeout: 2_000)

          reason
        end

      # 64 KiB of zeros was read whole, then found not to be a plain message.
      assert results == [{:decode, :not_plain_message}, {:decode, :packet_too_large}]
    end

    test "reports connection failures" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary])
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      # Windows retries a refused SYN for about 2 s, so the timeout can win that race.
      assert {:error, %Error{reason: {:socket, reason}}} =
               Connection.create({127, 0, 0, 1}, port, dc: 2, timeout: 5_000)

      assert reason in [:econnrefused, :timeout]
    end
  end

  test "errors have readable messages" do
    error = Error.new({:transport, -404})
    assert Exception.message(error) == "MTProto error: {:transport, -404}"
  end

  defp inner_dc(opts) do
    rsa = FakeServer.rsa()
    {state, body} = Handshake.start([rsa_keys: [rsa.public]] ++ opts)
    {_server, answer} = FakeServer.answer(FakeServer.new(), body)
    {:send, _state, request} = Handshake.handle(state, answer)

    %{encrypted_data: encrypted} =
      request
      |> IO.iodata_to_binary()
      |> MTProto.decode!()

    FakeServer.unpad(encrypted, rsa).dc
  end

  # The answer with its encrypted object changed, sealed again as the server would.
  defp reseal(state, answer, change) do
    {:ok, inner} = Cipher.open(answer.encrypted_answer, state.tmp)

    sealed =
      inner
      |> change.()
      |> MTProto.encode()
      |> Cipher.seal(state.tmp, &:crypto.strong_rand_bytes/1)

    %{answer | encrypted_answer: sealed}
  end

  # Runs the exchange until the server's `count`-th answer after resPQ
  # (1: server_DH_params_ok, 2: dh_gen_*), then returns the client state and that answer.
  defp exchange_until(count, outcome \\ :ok) do
    server = FakeServer.new(outcome)
    {state, body} = Handshake.start(dc: 2, rsa_keys: [server.rsa.public])
    {next_server, res_pq} = FakeServer.answer(server, body)
    {:send, next_state, request} = Handshake.handle(state, res_pq)
    {last_server, answer} = FakeServer.answer(next_server, request)

    case count do
      1 -> {next_state, MTProto.decode!(answer)}
      2 -> step_once(last_server, next_state, answer)
    end
  end

  defp step_once(server, state, answer) do
    {:send, next_state, request} = Handshake.handle(state, answer)
    {_server, final} = FakeServer.answer(server, request)
    {next_state, MTProto.decode!(final)}
  end

  defp error({:error, %Error{reason: reason}}), do: reason

  defp flip_last_byte(bytes) do
    size = byte_size(bytes) - 1
    {head, <<last>>} = :erlang.split_binary(bytes, size)
    <<head::binary, Bitwise.bxor(last, 1)>>
  end

  defp encode(object) do
    object
    |> MTProto.encode()
    |> IO.iodata_to_binary()
  end

  defp listen(handler) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, <<0xEE, 0xEE, 0xEE, 0xEE>>} = :gen_tcp.recv(socket, 4, 5_000)
        handler.(socket)
        :gen_tcp.close(listener)
      end)

    {port, task}
  end

  defp serve(socket, server) do
    case receive_body(socket) do
      {:ok, body} ->
        {server, answer} = FakeServer.answer(server, body)

        :ok = :gen_tcp.send(socket, frame_plain(answer))

        serve(socket, server)

      :closed ->
        :ok
    end
  end

  defp frame_plain(body) do
    4
    |> PlainMessage.wrap(body)
    |> Intermediate.frame()
  end

  defp reply_once(socket, reply) do
    {:ok, _body} = receive_body(socket)
    :ok = :gen_tcp.send(socket, reply)
    :gen_tcp.close(socket)
  end

  defp receive_body(socket) do
    with {:ok, <<size::little-32>>} <- :gen_tcp.recv(socket, 4, 5_000),
         {:ok, packet} <- :gen_tcp.recv(socket, size, 5_000),
         {:ok, _msg_id, body} <- PlainMessage.unwrap(packet) do
      {:ok, body}
    else
      _closed -> :closed
    end
  end
end
