defmodule Telixir.MTProto.FakeTlsTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Transport.FakeTls
  alias Telixir.MTProto.Vectors

  doctest Telixir.MTProto.Transport.FakeTls

  describe "hello/4" do
    test "matches mtcute byte for byte, from the same random bytes" do
      vectors = Vectors.read("hello", "fake_tls_vectors.txt")
      assert length(vectors) == 3

      for [seed, domain, secret, <<time::32>>, expected] <- vectors do
        assert FakeTls.hello(secret, domain, time, stream(seed)) == expected
      end
    end
  end

  describe "hello/4, its shape" do
    test "the shortest and longest domains: lengths agree, SNI is the domain, signed with time" do
      secret = :crypto.strong_rand_bytes(16)

      for domain <- ["a", :binary.copy("a", 182)], time <- [0, 1_765_000_000, 0xFFFFFFFF] do
        hello = FakeTls.hello(secret, domain, time, &:crypto.strong_rand_bytes/1)

        assert <<22, 3, 1, length::16, body::binary-size(length)>> = hello
        assert <<1, inner::24, _rest::binary>> = body
        assert inner == length - 4
        assert :binary.match(hello, <<0, byte_size(domain)::16, domain::binary>>) != :nomatch
        assert signed_time(hello, secret) == time
        refute signed_time(hello, :crypto.strong_rand_bytes(16)) == time
      end
    end

    test "two hellos differ: random, key shares and extension order are drawn each time" do
      secret = <<1::128>>
      one = FakeTls.hello(secret, "a.b", 1, &:crypto.strong_rand_bytes/1)
      two = FakeTls.hello(secret, "a.b", 1, &:crypto.strong_rand_bytes/1)
      refute one == two
    end
  end

  describe "answer_valid?/3" do
    test "only an answer signed with the secret over the client's random" do
      secret = :crypto.strong_rand_bytes(16)
      client_random = :crypto.strong_rand_bytes(32)
      answer = signed_answer(secret, client_random, 100)

      assert FakeTls.answer_valid?(answer, client_random, secret)
      refute FakeTls.answer_valid?(answer, :crypto.strong_rand_bytes(32), secret)
      refute FakeTls.answer_valid?(answer, client_random, :crypto.strong_rand_bytes(16))
      flipped = flip_last(answer)
      refute FakeTls.answer_valid?(flipped, client_random, secret)
    end

    test "an answer too short to hold a random" do
      for answer <- [<<>>, :binary.copy(<<0>>, 42)] do
        refute FakeTls.answer_valid?(answer, <<0::256>>, <<0::128>>)
      end
    end
  end

  describe "connect/5, against scripted servers" do
    test "a signed answer whose data record is empty, and the socket as asked after" do
      port = serve(fn client, secret, random -> send_answer(client, secret, random, 0) end)

      assert {:ok, socket} =
               FakeTls.connect(
                 ~c"localhost",
                 port,
                 {<<1::128>>, "a.b"},
                 [:binary, active: :once],
                 2_000
               )

      assert :inet.getopts(socket, [:active]) == {:ok, active: :once}
    end

    test "an alert instead of a ServerHello, or a ServerHello without what follows" do
      alert = fn client, _secret, _random -> :gen_tcp.send(client, <<21, 3, 3, 0, 2, 2, 40>>) end

      cut = fn client, secret, random ->
        answer = signed_answer(secret, random, 10)
        :ok = :gen_tcp.send(client, binary_part(answer, 0, 20))
        :gen_tcp.close(client)
      end

      wrong_middle = fn client, secret, random ->
        <<hello::binary-size(127), _middle::binary-11, rest::binary>> =
          signed_answer(secret, random, 10)

        :gen_tcp.send(client, [hello, <<23, 3, 3, 0, 1, 1, 23, 3, 3, 0, 10>>, rest])
      end

      for {script, error} <- [
            {alert, {:fake_tls, :bad_answer}},
            {cut, {:fake_tls, :closed}},
            {wrong_middle, {:fake_tls, :bad_answer}}
          ] do
        port = serve(script)

        assert FakeTls.connect(~c"localhost", port, {<<1::128>>, "a.b"}, [:binary], 2_000) ==
                 {:error, error}
      end
    end

    test "nothing listening: the socket's error, before any hello" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary])
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      # Windows retries a refused connect for about 2 s, so a short timeout ends it first.
      assert {:error, reason} =
               FakeTls.connect(~c"localhost", port, {<<1::128>>, "a.b"}, [:binary], 500)

      assert reason in [:econnrefused, :timeout]
    end
  end

  describe "wrap/1 and unwrap/2" do
    test "record sizes at the 2878-byte limit; each binary in its own records" do
      assert FakeTls.wrap([]) == []
      assert FakeTls.wrap([<<>>]) == []
      assert sizes(FakeTls.wrap([:binary.copy("x", 2_878)])) == [2_878]
      assert sizes(FakeTls.wrap([:binary.copy("x", 2_879)])) == [2_878, 1]
      assert sizes(FakeTls.wrap(["ab", "c"])) == [2, 1]
    end

    test "round trip, cut anywhere, through the buffer" do
      payload = :crypto.strong_rand_bytes(6_000)
      records = FakeTls.wrap([payload])
      wire = IO.iodata_to_binary(records)

      for cut <- [0, 1, 3, 5, 2_883, byte_size(wire)] do
        {first, second} = :erlang.split_binary(wire, cut)
        assert {:ok, one, buffer} = FakeTls.unwrap(first, <<>>)
        assert {:ok, two, <<>>} = FakeTls.unwrap(second, buffer)
        assert IO.iodata_to_binary([one, two]) == payload
      end
    end

    test "an empty record, and anything but application data in TLS 1.2 framing" do
      assert FakeTls.unwrap(<<23, 3, 3, 0, 0, 23, 3, 3, 0, 1, "a">>, <<>>) ==
               {:ok, ["", "a"], <<>>}

      for bad <- [<<22, 3, 3, 0, 1, 0>>, <<23, 3, 1, 0, 1, 0>>, <<23, 4>>, <<24>>] do
        assert FakeTls.unwrap(bad, <<>>) == {:error, :tls_record}
      end

      assert FakeTls.unwrap(<<23, 3, 3, 0, 1, "a", 21, 3, 3, 0, 2, 2, 40>>, <<>>) ==
               {:error, :tls_record}
    end
  end

  # The time the hello's random carries, when it's signed with `secret`.
  defp signed_time(<<head::binary-11, random::binary-32, rest::binary>>, secret) do
    <<_mac::binary-28, last::little-32>> =
      :crypto.mac(:hmac, :sha256, secret, [head, <<0::256>>, rest])

    <<_given::binary-28, stamped::little-32>> = random
    Bitwise.bxor(last, stamped)
  end

  # What a proxy with `secret` answers: ServerHello, ChangeCipherSpec, `size` bytes of data.
  defp signed_answer(secret, client_random, size) do
    server_hello = <<2, 0, 0, 118, 3, 3, 0::256, :crypto.strong_rand_bytes(86)::binary>>
    data = :crypto.strong_rand_bytes(size)

    answer =
      <<22, 3, 3, byte_size(server_hello)::16, server_hello::binary, 20, 3, 3, 0, 1, 1, 23, 3, 3,
        size::16, data::binary>>

    <<head::binary-11, _zero::binary-32, rest::binary>> = answer
    random = :crypto.mac(:hmac, :sha256, secret, [client_random, answer])
    <<head::binary, random::binary, rest::binary>>
  end

  defp send_answer(client, secret, random, size),
    do: :gen_tcp.send(client, signed_answer(secret, random, size))

  defp flip_last(answer) do
    size = byte_size(answer) - 1
    {head, <<last>>} = :erlang.split_binary(answer, size)
    <<head::binary, Bitwise.bxor(last, 1)>>
  end

  defp sizes(records),
    do:
      for(<<23, 3, 3, size::16, _part::binary-size(size) <- IO.iodata_to_binary(records)>>,
        do: size
      )

  # A server for one client with secret <<1::128>>: reads the hello, then runs `script`.
  defp serve(script) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)

    _server =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(listener)
        {:ok, <<22, 3, 1, length::16>>} = :gen_tcp.recv(client, 5)

        {:ok, <<_head::binary-6, random::binary-32, _rest::binary>>} =
          :gen_tcp.recv(client, length)

        script.(client, <<1::128>>, random)
        Process.sleep(:infinity)
      end)

    port
  end

  # The vectors' random bytes: SHA-256(seed <> counter) blocks, consumed in order.
  defp stream(seed) do
    {:ok, agent} = Agent.start_link(fn -> {0, <<>>} end)

    fn size ->
      Agent.get_and_update(agent, fn state -> take(seed, size, state) end)
    end
  end

  defp take(_seed, size, {counter, pool}) when byte_size(pool) >= size do
    {out, rest} = :erlang.split_binary(pool, size)
    {out, {counter, rest}}
  end

  defp take(seed, size, {counter, pool}) do
    block = :crypto.hash(:sha256, [seed, <<counter::32>>])
    take(seed, size, {counter + 1, pool <> block})
  end
end
