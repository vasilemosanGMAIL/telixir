defmodule Telixir.MTProto.FramingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Telixir.MTProto.MsgId
  alias Telixir.MTProto.Transport.Intermediate

  doctest Telixir.MTProto.MsgId
  doctest Telixir.MTProto.PlainMessage
  doctest Telixir.MTProto.Transport.Intermediate

  describe "intermediate transport" do
    property "split/1 recovers framed payloads from any chunking" do
      check all(
              payloads <- list_of(binary(min_length: 8, max_length: 64), max_length: 5),
              cut <- integer(0..400)
            ) do
        stream =
          payloads
          |> Enum.map(&Intermediate.frame/1)
          |> IO.iodata_to_binary()

        cut = min(cut, byte_size(stream))
        <<first::binary-size(^cut), second::binary>> = stream

        assert {:ok, head, rest} = Intermediate.split(first)
        assert {:ok, tail, ""} = Intermediate.split(rest <> second)
        assert head ++ tail == payloads
      end
    end

    property "feed/2 recovers packets from any chunking, frames large and small" do
      check all(
              # A 4-byte payload reads as a transport error code; real messages are longer.
              sizes <-
                list_of(
                  one_of([
                    integer(0..3),
                    integer(5..64),
                    integer(65..17_000),
                    integer(17_000..70_000)
                  ]),
                  max_length: 8
                ),
              errors <- list_of(member_of([-404, -429]), max_length: 2),
              chunk <- integer(1..10_000),
              max_runs: 60
            ) do
        payloads = for size <- sizes, do: :crypto.strong_rand_bytes(size)
        error_frames = for code <- errors, do: <<4::little-32, code::little-signed-32>>
        framed = Enum.map(payloads, &Intermediate.frame/1)
        stream = IO.iodata_to_binary([framed, error_frames])

        {packets, buffer} =
          stream
          |> chunks(chunk)
          |> Enum.reduce({[], <<>>}, fn bytes, {got, buffer} ->
            {:ok, new, next} = Intermediate.feed(buffer, bytes)
            {got ++ new, next}
          end)

        assert packets == payloads ++ for(code <- errors, do: {:transport_error, code})
        assert buffer == <<>>
      end
    end

    test "feed/2 keeps a large frame as chunks and refuses oversized ones" do
      payload = :crypto.strong_rand_bytes(100_000)
      [first, second, third] = chunks(<<100_000::little-32, payload::binary>>, 40_000)

      {:ok, [], {:frame, 100_004, 40_000, [_one]} = started} = Intermediate.feed(<<>>, first)
      {:ok, [], waiting} = Intermediate.feed(started, second)
      assert {:ok, [^payload], <<>>} = Intermediate.feed(waiting, third)

      assert Intermediate.feed(<<>>, <<0x7FFFFFFF::little-32, 1>>) ==
               {:error, :packet_too_large}
    end

    test "huge lengths are refused" do
      assert Intermediate.split(<<0x7FFFFFFF::little-32, 1, 2>>) == {:error, :packet_too_large}
    end

    test "complete oversized packets are refused, including after a valid packet" do
      size = 16 * 1024 * 1024 + 4
      packet = <<size::little-32, 0::size(size)-unit(8)>>
      assert Intermediate.split(packet) == {:error, :packet_too_large}

      assert Intermediate.split(<<4::little-32, "abcd", packet::binary>>) ==
               {:error, :packet_too_large}
    end

    test "the maximum packet size is accepted" do
      payload = :binary.copy(<<0>>, 16 * 1024 * 1024)

      framed =
        payload
        |> Intermediate.frame()
        |> IO.iodata_to_binary()

      assert {:ok, [^payload], <<>>} = Intermediate.split(framed)
    end

    test "the client tag" do
      assert Intermediate.tag() == <<0xEE, 0xEE, 0xEE, 0xEE>>
    end
  end

  describe "message ids" do
    property "are divisible by 4 and strictly increasing" do
      check all(steps <- list_of(integer(-1_000..1_000_000), min_length: 1)) do
        now = System.os_time(:nanosecond)

        Enum.reduce(steps, {0, now}, fn step, {last, time} ->
          id = MsgId.next(last, 0, time + step)
          assert rem(id, 4) == 0
          assert id > last
          {id, time + step}
        end)
      end
    end

    test "apply the server time offset" do
      now = 1_700_000_000 * 1_000_000_000
      assert seconds(MsgId.next(0, 30, now)) == 1_700_000_030

      current = System.os_time(:second)
      assert seconds(MsgId.next(0, 0)) in (current - 1)..(current + 1)
    end
  end

  defp seconds(msg_id), do: Bitwise.bsr(msg_id, 32)

  defp chunks(binary, size) when byte_size(binary) <= size, do: [binary]

  defp chunks(binary, size) do
    <<head::binary-size(^size), rest::binary>> = binary
    [head | chunks(rest, size)]
  end
end
