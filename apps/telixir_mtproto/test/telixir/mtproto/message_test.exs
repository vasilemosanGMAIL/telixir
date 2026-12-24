defmodule Telixir.MTProto.MessageTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Crypto.IGE
  alias Telixir.MTProto.EncryptedMessage
  alias Telixir.MTProto.Error
  alias Telixir.MTProto.FakeDC
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Inbox
  alias Telixir.MTProto.Session.Pending
  alias Telixir.MTProto.Session.Seen
  alias Telixir.MTProto.Vectors
  alias Telixir.TL.MTProto

  doctest Telixir.MTProto.Service
  doctest Telixir.MTProto.Session.Seen

  describe "reference vectors (Telethon, key derivation checked against mtcute)" do
    test "message key and IV for both directions" do
      for [key, msg_key, client_key, client_iv, server_key, server_iv] <- Vectors.read("msg_keys") do
        auth_key = AuthKey.new(key)
        assert EncryptedMessage.keys(auth_key, msg_key, :client) == {client_key, client_iv}
        assert EncryptedMessage.keys(auth_key, msg_key, :server) == {server_key, server_iv}
      end
    end

    test "whole encrypted messages, byte for byte" do
      for [key, salt, session_id, msg_id, seq_no, body, padding, packet] <-
            Vectors.read("message") do
        auth_key = AuthKey.new(key)
        <<msg_id::signed-64>> = msg_id
        <<seq_no::signed-32>> = seq_no
        header = %{salt: salt, session_id: session_id, msg_id: msg_id, seq_no: seq_no}
        padding_source = fn size when size == byte_size(padding) -> padding end
        ours = EncryptedMessage.encrypt(auth_key, header, body, :client, padding_source)
        assert IO.iodata_to_binary(ours) == packet

        assert {:ok, decrypted} = EncryptedMessage.decrypt(auth_key, packet, :client)
        assert decrypted == Map.put(header, :body, body)
      end
    end
  end

  describe "encrypted messages" do
    property "decrypt undoes encrypt, with 12 to 27 bytes of padding" do
      auth_key = FakeDC.random_key()

      check all(words <- integer(0..100), sender <- member_of([:client, :server])) do
        body = :crypto.strong_rand_bytes(words * 4)
        header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}

        packet = encrypt(auth_key, header, body, sender)

        assert rem(byte_size(packet) - 24, 16) == 0
        assert {:ok, %{body: ^body}} = EncryptedMessage.decrypt(auth_key, packet, sender)
      end
    end

    test "rejects other keys, tampering, the wrong direction and bad framing" do
      auth_key = FakeDC.random_key()
      header = %{salt: <<1::64>>, session_id: <<2::64>>, msg_id: 4, seq_no: 1}

      packet = encrypt(auth_key, header, "abcd", :server)

      other = FakeDC.random_key()

      assert EncryptedMessage.decrypt(other, packet, :server) == {:error, :auth_key_id_mismatch}
      assert EncryptedMessage.decrypt(auth_key, packet, :client) == {:error, :msg_key_mismatch}
      assert EncryptedMessage.decrypt(auth_key, packet <> "x", :server) == {:error, :bad_length}

      <<head::binary-24, first, rest::binary>> = packet
      tampered = <<head::binary, Bitwise.bxor(first, 1), rest::binary>>
      assert EncryptedMessage.decrypt(auth_key, tampered, :server) == {:error, :msg_key_mismatch}
    end

    test "rejects wrong lengths and padding inside a valid message" do
      auth_key = FakeDC.random_key()

      # {length field, bytes after the 32-byte header (whole blocks), expected error}
      for {length, after_header, reason} <- [
            {6, 32, :bad_length},
            {64, 32, :bad_length},
            {24, 32, :bad_padding},
            {28, 32, :bad_padding},
            {4, 1040, :bad_padding}
          ] do
        plaintext =
          <<1::64, 2::64, 5::64, 1::32, length::little-32>> <> :binary.copy(<<0>>, after_header)

        msg_key = EncryptedMessage.msg_key(auth_key, plaintext, :server)
        {key, iv} = EncryptedMessage.keys(auth_key, msg_key, :server)
        packet = auth_key.id <> msg_key <> IGE.encrypt(plaintext, key, iv)
        assert EncryptedMessage.decrypt(auth_key, packet, :server) == {:error, reason}
      end
    end
  end

  describe "Service.classify/1" do
    test "containers, nested gzip and invalid data" do
      inner = %{msg_id: 1, seq_no: 1, body: <<0x347773C5::little-32, 1::little-64, 2::little-64>>}

      container =
        [inner]
        |> Service.container()
        |> IO.iodata_to_binary()

      assert Service.classify(container) == {:container, [inner]}

      gzipped = FakeDC.gzip(container)
      assert Service.classify(gzipped) == {:container, [inner]}

      assert {:invalid, %Telixir.TL.DecodeError{}} =
               Service.classify(<<0x73F1F8DC::little-32, 2::little-32>>)

      bad_gzip = FakeDC.encode(%{_: :gzip_packed, packed_data: "nope"})
      assert {:invalid, %Telixir.TL.DecodeError{reason: :bad_gzip}} = Service.classify(bad_gzip)

      assert {:invalid, %Telixir.TL.DecodeError{}} =
               Service.classify(<<0x347773C5::little-32, 1>>)
    end

    test "gzip in gzip is refused: unpacking always ends" do
      pong = <<0x347773C5::little-32, 1::little-64, 2::little-64>>
      once = FakeDC.gzip(pong)
      twice = FakeDC.gzip(once)

      assert {:service, %{_: :pong}} = Service.classify(once)
      assert {:invalid, %Telixir.TL.DecodeError{reason: :malformed}} = Service.classify(twice)

      assert {:rpc_result, 9, {:invalid, %Telixir.TL.DecodeError{reason: :malformed}}} =
               Service.classify(<<0xF35C6D01::little-32, 9::little-64, twice::binary>>)
    end

    test "rpc results: raw bytes, gzip, errors and broken payloads" do
      result = fn bytes ->
        Service.classify(<<0xF35C6D01::little-32, 9::little-64, bytes::binary>>)
      end

      error = FakeDC.encode(%{_: :rpc_error, error_code: 400, error_message: "BAD"})

      gzipped = FakeDC.gzip("abcd")
      assert result.(gzipped) == {:rpc_result, 9, {:ok, "abcd"}}
      assert result.(error) == {:rpc_result, 9, {:rpc_error, 400, "BAD"}}
      assert {:rpc_result, 9, {:invalid, _error}} = result.(<<0x2144CA19::little-32, 1>>)
      assert {:rpc_result, 9, {:invalid, _error}} = result.(<<0x3072CFA1::little-32, 3, "bad">>)
    end

    test "anything unknown is an update" do
      update = FakeDC.encode(%{_: :updatesTooLong})
      assert Service.classify(update) == {:update, update}
    end

    test "acks and content-related seq_no" do
      ack =
        [1, 2]
        |> Service.ack()
        |> IO.iodata_to_binary()

      assert MTProto.decode!(ack) == %{
               _: :msgs_ack,
               msg_ids: [1, 2]
             }

      assert Service.content_related?(1)
      refute Service.content_related?(2)
    end
  end

  describe "Session.Inbox" do
    setup do
      data = Data.new(owner: self(), host: {127, 0, 0, 1}, auth_key: FakeDC.auth_result())
      {:ok, data: data}
    end

    test "an announced answer that was received is acked again, and not asked for", %{data: data} do
      {tracked, from} = track(data, 8)
      answer = %{message(tracked, rpc_result(8, "abcd"), 1) | msg_id: 77}
      {answered, [{:reply, ^from, {:ok, "abcd"}}]} = Inbox.handle(tracked, answer)
      flushed = %{answered | acks: [], ack_count: 0}

      for notice <- [detailed(8, 77), new_detailed(77)] do
        assert {next, []} = Inbox.handle(flushed, message(flushed, notice, 2))
        assert next.acks == [77]
        assert next.wanted == %{}
      end
    end

    test "one received inside a container counts as received", %{data: data} do
      {tracked, from} = track(data, 8)
      body = container([%{msg_id: 77, seq_no: 1, body: rpc_result(8, "abcd")}])
      {answered, [{:reply, ^from, _reply}]} = Inbox.handle(tracked, message(tracked, body, 2))

      notice = %{message(answered, detailed(8, 77), 2) | msg_id: 1_005}
      assert {next, []} = Inbox.handle(answered, notice)
      assert next.acks == [77, 77]
    end

    test "one still needed is asked for, not acked; once it comes, acked", %{data: data} do
      {tracked, from} = track(data, 8)
      {next, effects} = Inbox.handle(tracked, message(tracked, detailed(8, 77), 2))
      assert effects == [{:timer, {{:timeout, :answers}, 0, :ask}}]
      assert next.acks == []
      assert %{77 => {8, 0, _now}} = next.wanted

      # The server says it again: nothing more to do.
      again = %{message(next, detailed(8, 77), 2) | msg_id: 1_005}
      assert {same, []} = Inbox.handle(next, again)
      assert same.acks == []
      assert same.wanted == next.wanted

      answer = %{message(same, rpc_result(8, "abcd"), 1) | msg_id: 77}
      assert {done, [{:reply, ^from, {:ok, "abcd"}}]} = Inbox.handle(same, answer)
      assert done.acks == [77]
      assert done.wanted == %{}
    end

    test "a new message the server announces is asked for too", %{data: data} do
      assert {next, [{:timer, _ask}]} = Inbox.handle(data, message(data, new_detailed(77), 2))
      assert next.acks == []

      update = %{message(next, FakeDC.encode(%{_: :updatesTooLong}), 1) | msg_id: 77}
      assert {done, [{:update, _body}]} = Inbox.handle(next, update)
      assert done.acks == [77]
      assert done.wanted == %{}
    end

    test "an answer nobody waits for: neither acked nor asked for", %{data: data} do
      # Its caller timed out (or the request was sent again under another id).
      assert {next, []} = Inbox.handle(data, message(data, detailed(8, 77), 2))
      assert next.acks == []
      assert next.wanted == %{}
    end

    test "an announced id that can't be the server's is ignored", %{data: data} do
      {tracked, _from} = track(data, 8)

      for id <- [0, 76] do
        assert {next, []} = Inbox.handle(tracked, message(tracked, detailed(8, id), 2))
        assert {next.acks, next.wanted} == {[], %{}}
      end
    end

    test "a message older than the ids kept: a result still counts, another only if asked for",
         %{data: data} do
      {tracked, from} = track(data, 8)
      seen = Enum.reduce(1..512, nil, fn id, acc -> elem(Seen.check(acc, id * 4 + 1), 1) end)
      full = %{tracked | seen: seen}

      result = %{message(full, rpc_result(8, "abcd"), 1) | msg_id: 77}
      assert {next, [{:reply, ^from, {:ok, "abcd"}}]} = Inbox.handle(full, result)
      # Replayed: its request is gone.
      assert {_data, []} = Inbox.handle(next, result)

      update = %{message(full, FakeDC.encode(%{_: :updatesTooLong}), 1) | msg_id: 81}
      assert {_data, []} = Inbox.handle(full, update)

      notice = %{message(full, new_detailed(81), 2) | msg_id: 3_001}
      {asked, [{:timer, _ask}]} = Inbox.handle(full, notice)
      assert {done, [{:update, _body}]} = Inbox.handle(asked, update)
      assert done.wanted == %{}
      # Asked for once, so taken once.
      assert {_data, []} = Inbox.handle(done, update)

      # Sent again inside a new container: not a replay.
      body = container([%{msg_id: 85, seq_no: 1, body: FakeDC.encode(%{_: :updatesTooLong})}])

      assert {_data, [{:update, _body}]} =
               Inbox.handle(full, %{message(full, body, 2) | msg_id: 3_005})
    end

    test "an inner message sent again in another container is only acked again", %{data: data} do
      inner = %{msg_id: 77, seq_no: 1, body: FakeDC.encode(%{_: :updatesTooLong})}
      {next, [{:update, _body}]} = Inbox.handle(data, message(data, container([inner]), 2))
      again = %{message(next, container([inner]), 2) | msg_id: 1_005}
      assert {resent, []} = Inbox.handle(next, again)
      assert resent.acks == [77, 77]
    end

    test "a message of another session, or with an id that isn't a server's, does nothing",
         %{data: data} do
      {tracked, _from} = track(data, 8)
      answer = message(tracked, rpc_result(8, "abcd"), 1)
      assert {_answered, [{:reply, _to, _reply}]} = Inbox.handle(tracked, answer)

      other = :crypto.strong_rand_bytes(8)
      assert Inbox.handle(tracked, %{answer | session_id: other}) == {tracked, []}

      for id <- [1_000, 1_002] do
        assert Inbox.handle(tracked, %{answer | msg_id: id}) == {tracked, []}
      end
    end

    test "a container in a container is dropped, what's next to it isn't", %{data: data} do
      update = FakeDC.encode(%{_: :updatesTooLong})
      nested = container([%{msg_id: 77, seq_no: 1, body: update}])

      body =
        container([
          %{msg_id: 81, seq_no: 0, body: FakeDC.gzip(nested)},
          %{msg_id: 85, seq_no: 1, body: update}
        ])

      assert {next, [{:update, ^update}]} = Inbox.handle(data, message(data, body, 2))
      assert next.acks == [85]
    end

    test "msgs_state_req: one state per message asked about", %{data: data} do
      question = FakeDC.encode(%{_: :msgs_state_req, msg_ids: [1_001, 1_005, 8]})
      assert {_data, [{:send, info}]} = Inbox.handle(data, message(data, question, 1))
      assert decoded(info) == %{_: :msgs_state_info, req_msg_id: 1_001, info: <<4, 3, 1>>}
    end

    test "msg_resend_req: all still pending, so repeated, each once", %{data: data} do
      {first, _from} = track(data, 8)
      {both, _from} = track(first, 12)
      question = FakeDC.encode(%{_: :msg_resend_req, msg_ids: [12, 8, 12]})
      assert {next, [{:repeat, [12, 8]}]} = Inbox.handle(both, message(both, question, 1))
      assert next.pending == both.pending
    end

    test "msg_resend_req with a request that's gone: the state of all, nothing repeated",
         %{data: data} do
      {tracked, _from} = track(data, 8)

      for ids <- [[8, 12], [77]] do
        question = FakeDC.encode(%{_: :msg_resend_req, msg_ids: ids})
        assert {_data, [{:send, info}]} = Inbox.handle(tracked, message(tracked, question, 1))
        assert %{_: :msgs_state_info, info: states} = decoded(info)
        assert byte_size(states) == length(ids)
      end
    end

    test "questions about nothing, or more messages than the spec allows, get no answer",
         %{data: data} do
      for name <- [:msgs_state_req, :msg_resend_req], count <- [0, 8_193] do
        ids = List.duplicate(77, count)
        question = FakeDC.encode(%{_: name, msg_ids: ids})
        assert {_data, []} = Inbox.handle(data, message(data, question, 1))
      end

      most = FakeDC.encode(%{_: :msgs_state_req, msg_ids: List.duplicate(77, 8_192)})
      assert {_data, [{:send, info}]} = Inbox.handle(data, message(data, most, 1))
      assert byte_size(decoded(info).info) == 8_192
    end

    test "unknown results and service messages are dropped", %{data: data} do
      unknown = rpc_result(12_345, "abcd")
      assert {_data, []} = Inbox.handle(data, message(data, unknown, 1))

      ack = FakeDC.encode(%{_: :msgs_ack, msg_ids: [1]})
      assert {_data, []} = Inbox.handle(data, message(data, ack, 2))

      assert {_data, []} =
               Inbox.handle(data, message(data, <<0x73F1F8DC::little-32, 2::little-32>>, 2))

      all = FakeDC.encode(%{_: :msgs_all_info, msg_ids: [8], info: <<2>>})
      assert {_data, []} = Inbox.handle(data, message(data, all, 2))
    end

    test "future_salts: the valid salt at once, and a timer for the next", %{data: data} do
      answer = future_salts(1_000, [{900, 4_500, 7}, {4_000, 7_600, 8}])
      {next, [{:timer, timer}]} = Inbox.handle(data, message(data, answer, 1))

      assert next.salt == <<7::little-64>>

      assert {{:timeout, :salts}, 3_002_000, {:switch, 8, {{:timeout, :salts}, 0, :fetch}}} =
               timer

      # Content-related: acked like any answer.
      assert next.acks == [1_001]
    end

    test "future_salts inside a container, next to a result", %{data: data} do
      from = {self(), make_ref()}
      {:ok, admitted, request} = Pending.admit(data, from, "", :rpc, :infinity)
      tracked = Data.track(admitted, 8, request)

      container =
        [
          %{msg_id: 1_003, seq_no: 1, body: future_salts(1_000, [{900, 4_500, 7}])},
          %{msg_id: 1_005, seq_no: 3, body: rpc_result(8, "abcd")}
        ]
        |> Service.container()
        |> IO.iodata_to_binary()

      {next, effects} = Inbox.handle(tracked, message(tracked, container, 2))

      assert [{:timer, {{:timeout, :salts}, _ms, :fetch}}, {:reply, ^from, {:ok, "abcd"}}] =
               effects

      assert next.salt == <<7::little-64>>
    end

    test "future_salts with nothing valid now keeps the salt", %{data: data} do
      expired = future_salts(10_000, [{100, 3_700, 7}])

      {next, [{:timer, {{:timeout, :salts}, 3_600_000, :fetch}}]} =
        Inbox.handle(data, message(data, expired, 1))

      assert next.salt == data.salt

      coming = future_salts(0, [{60, 3_660, 9}])

      {later, [{:timer, {_name, 62_000, {:switch, 9, _fetch}}}]} =
        Inbox.handle(data, message(data, coming, 1))

      assert later.salt == data.salt
    end

    test "bad_server_salt: the new salt, a resend, and the salts asked for again", %{data: data} do
      notice =
        FakeDC.encode(%{
          _: :bad_server_salt,
          bad_msg_id: 8,
          bad_msg_seqno: 1,
          error_code: 48,
          new_server_salt: 42
        })

      {next, effects} = Inbox.handle(data, message(data, notice, 2))
      assert effects == [{:resend, 8}, {:timer, {{:timeout, :salts}, 0, :fetch}}]
      assert next.salt == <<42::little-64>>
    end

    test "pongs and errors without a waiting caller are dropped", %{data: data} do
      pong = FakeDC.encode(%{_: :pong, msg_id: 99, ping_id: 0})
      assert {_data, []} = Inbox.handle(data, message(data, pong, 1))
    end

    test "a small result inside a big container is copied out of it", %{data: data} do
      from = {self(), make_ref()}

      {:ok, admitted, request} =
        Pending.admit(data, from, "", :rpc, :infinity)

      tracked = Data.track(admitted, 8, request)
      big_ack = FakeDC.encode(%{_: :msgs_ack, msg_ids: Enum.to_list(1..512)})
      filler = %{msg_id: 1_003, seq_no: 2, body: big_ack}
      answer = %{msg_id: 1_005, seq_no: 3, body: rpc_result(8, "abcd")}

      container =
        [filler, answer]
        |> Service.container()
        |> IO.iodata_to_binary()

      {_data, [{:reply, ^from, {:ok, "abcd"}} = reply]} =
        Inbox.handle(tracked, message(tracked, container, 2))

      {:reply, _from, {:ok, bytes}} = reply
      # Compared with a copy: OTP 27 reports the size of a heap binary in bits.
      copy = :binary.copy(bytes)
      assert :binary.referenced_byte_size(bytes) == :binary.referenced_byte_size(copy)
    end

    test "a message handled before is only acked again", %{data: data} do
      from = {self(), make_ref()}
      {:ok, admitted, request} = Pending.admit(data, from, "", :rpc, :infinity)
      tracked = Data.track(admitted, 8, request)
      answer = message(tracked, rpc_result(8, "abcd"), 1)

      {next, [{:reply, ^from, {:ok, "abcd"}}]} = Inbox.handle(tracked, answer)
      assert next.acks == [1_001]

      # Replayed, or resent by the server: no second reply, but acked again.
      assert {again, []} = Inbox.handle(next, answer)
      assert again.acks == [1_001, 1_001]

      update = FakeDC.encode(%{_: :updatesTooLong})
      inner = %{msg_id: 1_005, seq_no: 3, body: update}

      container =
        [inner]
        |> Service.container()
        |> IO.iodata_to_binary()

      packet = %{message(again, container, 2) | msg_id: 1_009}
      {handled, [{:update, _body}]} = Inbox.handle(again, packet)
      assert {resent, []} = Inbox.handle(handled, packet)
      assert Enum.take(resent.acks, 2) == [1_005, 1_005]
    end

    test "rpc errors and undecodable results reach the caller", %{data: data} do
      from = {self(), make_ref()}

      {:ok, admitted, request} =
        Pending.admit(data, from, "", :rpc, :infinity)

      tracked = Data.track(admitted, 8, request)
      broken = rpc_result(8, <<0x2144CA19::little-32>>)

      assert {_data, [{:reply, ^from, {:error, %Error{reason: {:decode, :malformed}}}}]} =
               Inbox.handle(tracked, message(tracked, broken, 1))
    end
  end

  describe "Session.Seen" do
    test "keeps at least the last 256 ids; an older one is :old, not new" do
      # Ids 5, 9, ..., 2_049: the 512th trims the list to the newest 256 (1_029 and up).
      seen = Enum.reduce(1..512, nil, fn id, acc -> elem(Seen.check(acc, id * 4 + 1), 1) end)

      # Kept as offsets from the first id, 5.
      assert {256, 1_020, 5, [2_044 | _older]} = seen
      assert Seen.check(seen, 5) == :old
      assert Seen.check(seen, 1_023) == :old
      assert Seen.check(seen, 1_025) == :old
      assert Seen.check(seen, 1_029) == :seen
      # Late but newer than the floor: new once.
      assert {:new, late} = Seen.check(seen, 1_027)
      assert Seen.check(late, 1_027) == :seen
    end

    test "real server ids are kept as small integers" do
      # A server message id: Unix time << 32, about 2^62, a bignum on the heap.
      first = 1_765_000_000 * 4_294_967_296 + 1
      ids = for step <- 1..510, do: first + step * 4
      seen = Enum.reduce([first | ids], nil, fn id, acc -> elem(Seen.check(acc, id), 1) end)

      assert {511, nil, ^first, kept} = seen
      assert Enum.all?(kept, &(:erts_debug.flat_size(&1) == 0))
      assert :erts_debug.flat_size(first) > 0
      assert Seen.check(seen, List.last(ids)) == :seen
      assert {:new, _seen} = Seen.check(seen, first + 2)
    end

    test "ids far from the base, beyond small integers, are still checked" do
      far = 1 + Bitwise.bsl(1, 61)
      {:new, first} = Seen.check(nil, 1)
      {:new, seen} = Seen.check(first, far)

      assert Seen.check(seen, far) == :seen
      assert Seen.check(seen, 1) == :seen
      assert {:new, _seen} = Seen.check(seen, far - 4)
      assert {:new, _seen} = Seen.check(seen, far + 4)
    end

    test "an id below the base before any trim is new once" do
      {:new, seen} = Seen.check(nil, 100)
      assert {:new, lower} = Seen.check(seen, 40)
      assert Seen.check(lower, 40) == :seen
      assert {2, nil, 100, [0, -60]} = lower
    end

    test "states: received, missed, newer than all, too old, and ids that aren't the server's" do
      seen = Enum.reduce(1..512, nil, fn id, acc -> elem(Seen.check(acc, id * 4 + 1), 1) end)
      assert Seen.statuses(seen, [2_049, 2_047, 2_053, 5, 8]) == <<4, 2, 3, 1, 1>>
      assert Seen.statuses(nil, [5, 8]) == <<3, 1>>
      assert Seen.statuses(seen, []) == <<>>
      assert Seen.member?(seen, 2_049)
      refute Seen.member?(seen, 5)
      refute Seen.member?(nil, 5)
    end

    property "an id is never new twice, in any order" do
      # A wide fixed range: integer() alone draws from a range that grows with the generation
      # size, too small early on for 300 distinct values (StreamData gives up after 10 repeats).
      check all(ids <- uniq_list_of(integer(-1_000_000_000..1_000_000_000), max_length: 700)) do
        {seen, news} =
          Enum.reduce(ids, {nil, 0}, fn id, {acc, count} ->
            case Seen.check(acc, id) do
              {:new, next} -> {next, count + 1}
              :seen -> {acc, count}
            end
          end)

        # Every id is new until the list is first trimmed, and none of them is new again.
        assert news >= min(length(ids), 512)
        assert Enum.all?(ids, &(Seen.check(seen, &1) in [:seen, :old]))
      end
    end
  end

  # A request sent as message `msg_id`, and its caller.
  defp track(data, msg_id) do
    from = {self(), make_ref()}
    {:ok, admitted, request} = Pending.admit(data, from, "", :rpc, :infinity)
    {Data.track(admitted, msg_id, %{request | seq_no: 1}), from}
  end

  defp detailed(msg_id, answer_id) do
    FakeDC.encode(%{
      _: :msg_detailed_info,
      msg_id: msg_id,
      answer_msg_id: answer_id,
      bytes: 4,
      status: 0
    })
  end

  defp new_detailed(answer_id),
    do: FakeDC.encode(%{_: :msg_new_detailed_info, answer_msg_id: answer_id, bytes: 4, status: 0})

  defp container(messages) do
    messages
    |> Service.container()
    |> IO.iodata_to_binary()
  end

  defp decoded(body) do
    body
    |> IO.iodata_to_binary()
    |> MTProto.decode!()
  end

  defp encrypt(auth_key, header, body, sender) do
    auth_key
    |> EncryptedMessage.encrypt(header, body, sender)
    |> IO.iodata_to_binary()
  end

  defp rpc_result(msg_id, bytes) do
    msg_id
    |> FakeDC.rpc_result(bytes)
    |> IO.iodata_to_binary()
  end

  defp future_salts(now, salts) do
    listed =
      for {since, until, salt} <- salts,
          do: %{_: :future_salt, valid_since: since, valid_until: until, salt: salt}

    FakeDC.encode(%{_: :future_salts, req_msg_id: 5, now: now, salts: listed})
  end

  defp message(data, body, seq_no),
    do: %{salt: <<0::64>>, session_id: data.session_id, msg_id: 1_001, seq_no: seq_no, body: body}
end
