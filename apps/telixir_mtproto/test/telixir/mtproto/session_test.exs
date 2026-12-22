defmodule Telixir.MTProto.SessionTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.FakeDC
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session
  alias Telixir.MTProto.Session.Codec
  alias Telixir.MTProto.Session.Data
  alias Telixir.TL.Api
  alias Telixir.TL.MTProto

  doctest Telixir.MTProto.Session.Codec

  @nearest %{_: :nearestDc, country: "MD", this_dc: 2, nearest_dc: 2}

  describe "encoding" do
    test "a field of the wrong type raises before anything is sent, without its value" do
      # Encoding runs in the caller, so no session is needed: nothing reaches it.
      for request <- [
            %{_: :"contacts.resolvePhone", phone: 999_661_234_567},
            %{_: :"messages.getHistory", peer: %{_: :inputPeerSelf}, limit: "secret-7531"}
          ] do
        {error, stack} =
          try do
            Session.invoke(self(), request)
          rescue
            exception -> {exception, __STACKTRACE__}
          end

        assert %ArgumentError{message: message} = error
        assert message =~ "can't encode #{inspect(request._)}"
        shown = Exception.format(:error, error, stack)
        refute shown =~ "999661234567"
        refute shown =~ "secret-7531"
      end
    end
  end

  describe "Codec" do
    test "a wrong value in a nested object is hidden too" do
      peer = %{_: :inputPeerUser, user_id: "secret-uid", access_hash: 1}
      request = %{_: :"messages.getHistory", peer: peer, limit: 1}

      error = assert_raise ArgumentError, fn -> Codec.encode!(request) end
      assert error.message =~ "can't encode :\"messages.getHistory\""
      refute error.message =~ "secret-uid"
    end

    test "a name the schema doesn't have raises the same way, naming it" do
      error = assert_raise ArgumentError, fn -> Codec.encode!(%{_: :"no.suchMethod"}) end
      assert error.message =~ "can't encode :\"no.suchMethod\""
    end

    test "a request with no name at all says so, without the fields" do
      error = assert_raise ArgumentError, fn -> Codec.encode!(%{phone: "+99966"}) end
      assert error.message =~ "can't encode nil"
      refute error.message =~ "99966"
    end

    test "a result that doesn't decode is an error, not a raise" do
      request = %{_: :"help.getNearestDc"}
      assert {:error, %Error{reason: {:decode, _why}}} = Codec.decode(request, <<1, 2, 3>>)
    end
  end

  describe "unknown_key options" do
    test ":forget (the default) carries its interval; :ask ignores one" do
      base = [owner: self(), host: {127, 0, 0, 1}]
      assert Data.new(base).unknown_key == {:forget, 300_000, nil}
      assert Data.new([forget_interval: 5] ++ base).unknown_key == {:forget, 5, nil}
      assert Data.new([unknown_key: :ask, forget_interval: 5] ++ base).unknown_key == :ask
    end
  end

  describe "with an existing auth key" do
    test "invoke/3 sends the request and decodes the result in the caller" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:fake_dc, %{body: body}}
      assert Api.decode!(body) == %{_: :"help.getNearestDc"}
    end

    test "a call made while the auth key is being created is sent once" do
      dc = FakeDC.start(nil, fn message, _conn -> [{:send, result(message, @nearest)}] end)
      session = start_session(dc, rsa_keys: [FakeServer.rsa().public])
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_received {:fake_dc, %{body: body}}
      assert %{_: :"help.getNearestDc"} = Api.decode!(body)
      Session.ping(session)
      assert_received {:fake_dc, %{body: ping}}
      assert %{_: :ping_delay_disconnect} = MTProto.decode!(ping)
      refute_received {:fake_dc, _duplicate}
    end

    test "requests are content-related: odd seq_no, increasing" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      {:ok, _first} = Session.invoke(session, %{_: :"help.getNearestDc"})
      {:ok, _second} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_received {:fake_dc, %{seq_no: 1}}
      assert_received {:fake_dc, %{seq_no: 3}}
    end

    test "a bad_server_salt makes the session switch salt and resend" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [{:send, bad_salt(message, 42)}]
            _resent -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_received {:fake_dc, %{salt: <<1::64>>}}
      assert_received {:fake_dc, %{salt: <<42::little-64>>}}
    end

    test "a bad msg_id makes the session fix its clock and resend" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [{:send, bad_msg(message, 17)}]
            _resent -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
    end

    test "requests that arrive together go in one container; a large one goes alone" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_received {:fake_dc, %{seq_no: 1}}

      large = [Api.encode(%{_: :"help.getNearestDc"}), :binary.copy(<<0>>, 20_000)]
      small = Api.encode(%{_: :"help.getNearestDc"})
      bodies = [large | List.duplicate(small, 5)]
      results = together(session, bodies)

      assert Enum.all?(results, &match?({:ok, _bytes}, &1))
      messages = for _index <- 1..6, do: received()
      {batched, alone} = Enum.split_with(messages, &Map.has_key?(&1, :container))
      assert length(alone) == 1 and byte_size(hd(alone).body) > 20_000
      containers = Enum.uniq(for message <- batched, do: message.container)
      assert [container] = containers
      assert length(batched) == 5
      # Inner messages are content-related and numbered before their container.
      assert Enum.all?(batched, &(rem(&1.seq_no, 2) == 1 and &1.msg_id < container))
    end

    test "a container the server rejects is resent, its requests alone" do
      session =
        start(fn message, conn ->
          case {message, conn.calls} do
            {%{container: id}, 0} -> [{:send, bad_salt(%{message | msg_id: id}, 42)}]
            {%{container: _id}, _later} -> []
            {_alone, _calls} -> [{:send, result(message, @nearest)}]
          end
        end)

      body = Api.encode(%{_: :"help.getNearestDc"})
      bodies = List.duplicate(body, 3)
      assert [{:ok, _one}, {:ok, _two}, {:ok, _three}] = together(session, bodies)

      resent = for _index <- 1..6, do: received()

      assert 3 ==
               Enum.count(
                 resent,
                 &(&1.salt == <<42::little-64>> and not is_map_key(&1, :container))
               )
    end

    test "a fatal bad_msg_notification naming a container fails every request in it" do
      session =
        start(fn
          %{container: id} = message, _conn -> [{:send, bad_msg(%{message | msg_id: id}, 18)}]
          message, _conn -> [{:send, result(message, @nearest)}]
        end)

      body = Api.encode(%{_: :"help.getNearestDc"})
      bodies = List.duplicate(body, 3)
      started = System.monotonic_time(:millisecond)
      results = together(session, bodies)
      elapsed = System.monotonic_time(:millisecond) - started

      assert Enum.all?(results, &match?({:error, %Error{reason: {:bad_msg, 18}}}, &1))
      # Answered by the notice, not by the 5 s call timeout.
      assert elapsed < 2_000
      {_state, data} = :sys.get_state(session)
      assert data.pending == %{}
    end

    test "64 requests together share one container; the 65th goes alone" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      body = Api.encode(%{_: :"help.getNearestDc"})
      bodies = List.duplicate(body, 65)

      results = together(session, bodies)
      assert Enum.all?(results, &match?({:ok, _bytes}, &1))
      messages = for _index <- 1..65, do: received()
      {batched, alone} = Enum.split_with(messages, &Map.has_key?(&1, :container))
      assert length(alone) == 1
      counts = Enum.frequencies_by(batched, & &1.container)
      assert Map.values(counts) == [64]
    end

    test "a 16 KiB body waits for a container; a larger one goes alone" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      small = Api.encode(%{_: :"help.getNearestDc"})
      limit = :binary.copy(<<0>>, 16_384)
      over = :binary.copy(<<0>>, 16_388)
      bodies = [limit, over, small, small]

      results = together(session, bodies)
      assert Enum.all?(results, &match?({:ok, _bytes}, &1))
      messages = for _index <- 1..4, do: received()
      {batched, alone} = Enum.split_with(messages, &Map.has_key?(&1, :container))
      assert [%{body: lone}] = alone
      # TL bodies are whole 4-byte words: 16,388 is the next size up.
      assert byte_size(lone) == 16_388
      assert length(batched) == 3
      assert Enum.any?(batched, &(byte_size(&1.body) == 16_384))
    end

    test "a container holds at most 256 KiB of bodies" do
      session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)
      body = :binary.copy(<<0>>, 16_000)
      bodies = List.duplicate(body, 20)

      results = together(session, bodies)
      assert Enum.all?(results, &match?({:ok, _bytes}, &1))
      messages = for _index <- 1..20, do: received()
      assert Enum.all?(messages, &Map.has_key?(&1, :container))
      # 16 bodies of 16,000 bytes are 256,000 bytes; a 17th would pass 262,144.
      counts = Enum.frequencies_by(messages, & &1.container)
      sizes = Map.values(counts)
      assert Enum.sort(sizes) == [4, 16]
    end

    test "requests queued while disconnected: a large one goes alone, the rest together" do
      session =
        start(fn message, conn ->
          if conn.calls == 0, do: [:close], else: [{:send, result(message, @nearest)}]
        end)

      first = Task.async(fn -> call(session) end)
      assert_receive {:telixir_mtproto, ^session, {:disconnected, _reason}}, 2_000
      # A flush message that comes while disconnected does nothing.
      send(session, :flush_requests)

      small = Api.encode(%{_: :"help.getNearestDc"})
      large = :binary.copy(<<0>>, 20_000)
      bodies = [large, small, small, small]
      tasks = Enum.map(bodies, fn body -> Task.async(fn -> Session.call(session, body) end) end)

      assert {:ok, _bytes} = Task.await(first, 5_000)
      later = Task.await_many(tasks, 5_000)
      assert Enum.all?(later, &match?({:ok, _bytes}, &1))
      # The first try, then after the reconnect: the first call, the large one, three more.
      messages = for _index <- 1..6, do: received()
      {batched, alone} = Enum.split_with(messages, &Map.has_key?(&1, :container))
      assert Enum.any?(alone, &(byte_size(&1.body) == 20_000))
      assert length(alone) == 3
      assert [_container] = Enum.uniq_by(batched, & &1.container)
      assert length(batched) == 3
    end

    test "other bad_msg_notification codes fail the call" do
      session = start(fn message, _conn -> [{:send, bad_msg(message, 18)}] end)
      assert {:error, %Error{reason: {:bad_msg, 18}}} = call(session)
    end

    test "containers, gzip_packed results and new_session_created" do
      session =
        start(fn message, _conn ->
          new_session =
            FakeDC.encode(%{
              _: :new_session_created,
              first_msg_id: 1,
              unique_id: 2,
              server_salt: 7
            })

          answer = FakeDC.rpc_result(message.msg_id, FakeDC.gzip(FakeDC.encode(@nearest)))

          items = [
            %{msg_id: 1_000_001, seq_no: 1, body: new_session},
            %{msg_id: 1_000_005, seq_no: 3, body: IO.iodata_to_binary(answer)}
          ]

          [{:send, Service.container(items)}]
        end)

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_receive {:fake_dc, %{body: <<0x62D6B459::little-32, _ids::binary>>}}, 2_000
    end

    test "RPC errors come back as errors" do
      session =
        start(fn message, _conn ->
          error = FakeDC.encode(%{_: :rpc_error, error_code: 420, error_message: "FLOOD_WAIT_3"})
          [{:send, FakeDC.rpc_result(message.msg_id, error)}]
        end)

      assert {:error, %Error{reason: {:rpc, 420, "FLOOD_WAIT_3"}}} = call(session)
    end

    test "results that don't decode are errors" do
      session =
        start(fn message, _conn ->
          [{:send, FakeDC.rpc_result(message.msg_id, <<1, 2, 3, 4>>)}]
        end)

      assert {:error, %Error{reason: {:decode, {:unknown_constructor, _id}}}} =
               Session.invoke(session, %{_: :"help.getNearestDc"})
    end

    test "updates go to the owner and get acked" do
      update = FakeDC.encode(%{_: :updatesTooLong})

      session =
        start(fn message, _conn ->
          [{:send, update}, {:send, result(message, @nearest)}]
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:telixir_mtproto, ^session, {:update, ^update}}, 2_000
      assert_receive {:fake_dc, %{body: <<0x62D6B459::little-32, _ids::binary>>}}, 2_000
    end

    test "ping/2 waits for the pong" do
      session =
        start(fn message, _conn ->
          %{ping_id: ping_id} = MTProto.decode!(message.body)
          [{:send, FakeDC.encode(%{_: :pong, msg_id: message.msg_id, ping_id: ping_id})}]
        end)

      assert Session.ping(session) == :ok
    end

    test "unanswered requests are resent after the connection drops" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [:close]
            _resent -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_received {:telixir_mtproto, ^session, {:disconnected, {:socket, :closed}}}
    end

    test "messages from another session, or with even ids, are ignored" do
      session =
        start(fn message, _conn ->
          other = %{message | session_id: <<0::64>>}
          [{:send, result(other, @nearest)}, {:send, result(message, @nearest)}]
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
    end
  end

  describe "questions about messages" do
    test "an announced answer is asked for, not acked, and reaches the caller once it comes" do
      test = self()

      session =
        start(fn message, _conn ->
          case question(message) do
            %{_: :msg_resend_req, msg_ids: [answer_id]} ->
              {_answer_id, body} = held_answer()
              [{:send_as, answer_id, body}]

            _request ->
              # The fake's own ids are 1 modulo 4: this one can't be the announcement's.
              answer_id = message.msg_id + 3
              send(test, {:held, self(), {answer_id, result(message, @nearest)}})
              [{:send_unacked, detailed(message, answer_id)}]
          end
        end)

      task = Task.async(fn -> Session.invoke(session, %{_: :"help.getNearestDc"}) end)
      assert_receive {:held, dc, {answer_id, _body} = held}
      assert_receive {:fake_dc, %{body: _request}}
      assert_receive {:fake_dc, %{body: asked}}
      assert MTProto.decode!(asked) == %{_: :msg_resend_req, msg_ids: [answer_id]}
      send(dc, held)
      assert Task.await(task) == {:ok, @nearest}
      # The first ack is for the answer, after it came.
      assert_receive {:fake_dc, %{body: ack}}
      assert MTProto.decode!(ack) == %{_: :msgs_ack, msg_ids: [answer_id]}
      assert %{wanted: wanted} = data(session)
      assert wanted == %{}
    end

    test "msgs_state_req is answered, without needing an ack" do
      session =
        start(fn message, _conn ->
          case question(message) do
            %{_: :msgs_state_info} -> []
            _request -> [{:send, state_req([5])}, {:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc, %{body: _request}}
      assert_receive {:fake_dc, %{body: body, seq_no: seq_no}}
      assert %{_: :msgs_state_info, info: <<2>>} = MTProto.decode!(body)
      assert rem(seq_no, 2) == 0
    end

    test "msg_resend_req: the same request again, under the same id, inside a container" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [{:send, resend_req([message.msg_id])}]
            _repeated -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc, %{msg_id: id, seq_no: seq_no, body: body} = first}
      refute Map.has_key?(first, :container)
      assert_receive {:fake_dc, %{msg_id: ^id, seq_no: ^seq_no, body: ^body, container: outer}}
      assert outer > id
      await_empty(session)
    end

    test "msg_resend_req repeats at most 1 MiB, one container per large body" do
      {:ok, ids} = Agent.start_link(fn -> [] end)

      session =
        start(fn message, conn ->
          sent = Agent.get_and_update(ids, &{&1, [message.msg_id | &1]})
          if conn.calls == 4, do: [{:send, resend_req(sent)}], else: []
        end)

      # Four bodies of 400 KB: two fit under 1 MiB.
      body = [Api.encode(%{_: :"help.getNearestDc"}), :binary.copy(<<0>>, 400_000)]
      parent = self()

      callers =
        for _index <- 1..4, do: spawn(fn -> send(parent, Session.call(session, body, 60_000)) end)

      sent = for _index <- 1..4, do: elem(assert_receive({:fake_dc, _message}), 1).msg_id
      pinger = spawn(fn -> Session.ping(session) end)
      assert_receive {:fake_dc, _ping}

      [first, second, third, fourth] = Enum.sort(sent)
      assert_receive {:fake_dc, %{msg_id: ^first, container: one}}
      assert_receive {:fake_dc, %{msg_id: ^second, container: two}}
      assert one != two
      refute_receive {:fake_dc, %{msg_id: ^third}}
      refute_received {:fake_dc, %{msg_id: ^fourth}}
      Enum.each([pinger | callers], &Process.exit(&1, :kill))
    end

    test "a connection lost while repeating keeps the requests" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [{:send, resend_req([message.msg_id])}, :close]
            _later -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
    end
  end

  describe "without an auth key" do
    test "creates one over the same connection, then answers" do
      dc = FakeDC.start(nil, fn message, _conn -> [{:send, result(message, @nearest)}] end)
      session = start_session(dc, rsa_keys: [FakeServer.rsa().public])
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}

      assert_received {:telixir_mtproto, ^session,
                       {:auth_key, %{auth_key: %Telixir.MTProto.AuthKey{}}}}
    end

    test "other transport errors (-429: too many connections) reconnect, keep the key, resend" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          case conn.calls do
            0 -> [{:raw, <<4::little-32, -429::little-32>>}, :close]
            _again -> [{:send, result(message, @nearest)}]
          end
        end)

      session = start_session(dc, auth_key: auth, unknown_key: :ask)
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:telixir_mtproto, ^session, {:disconnected, {:transport, -429}}}
      refute_received {:telixir_mtproto, ^session, {:auth_key_unknown, _id, _streak}}
      refute_received {:telixir_mtproto, ^session, {:auth_key, _result}}
    end

    test "a -404 transport error drops the key and makes a new one" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          case conn.calls do
            0 -> [{:raw, <<4::little-32, -404::little-32>>}, :close]
            _new_key -> [{:send, result(message, @nearest)}]
          end
        end)

      session =
        start_session(dc, auth_key: auth, rsa_keys: [FakeServer.rsa().public])

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:telixir_mtproto, ^session, {:disconnected, {:transport, -404}}}
      assert_received {:telixir_mtproto, ^session, {:auth_key, _result}}
    end

    test "-404s in a row make one new key per forget_interval, not one each" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          if conn.calls < 2,
            do: [{:raw, <<4::little-32, -404::little-32>>}, :close],
            else: [{:send, result(message, @nearest)}]
        end)

      session = start_session(dc, auth_key: auth, rsa_keys: [FakeServer.rsa().public])
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}

      # The first -404 made a key; the second, too soon after, kept it and only reconnected.
      assert_received {:telixir_mtproto, ^session, {:auth_key, _result}}
      refute_received {:telixir_mtproto, ^session, {:auth_key, _again}}
    end

    test "after forget_interval, a -404 makes a new key again" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          if conn.calls < 2,
            do: [{:raw, <<4::little-32, -404::little-32>>}, :close],
            else: [{:send, result(message, @nearest)}]
        end)

      session =
        start_session(dc,
          auth_key: auth,
          rsa_keys: [FakeServer.rsa().public],
          forget_interval: 0
        )

      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      assert_received {:telixir_mtproto, ^session, {:auth_key, _first}}
      assert_received {:telixir_mtproto, ^session, {:auth_key, _second}}
    end

    test "with unknown_key: :ask, a -404 keeps the key and asks the owner" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          case conn.calls do
            0 -> [{:raw, <<4::little-32, -404::little-32>>}, :close]
            _same_key -> [{:send, result(message, @nearest)}]
          end
        end)

      session = start_session(dc, auth_key: auth, unknown_key: :ask)

      # A forged -404 only costs a reconnect: the same key answers afterwards.
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      key_id = auth.auth_key.id
      assert_received {:telixir_mtproto, ^session, {:auth_key_unknown, ^key_id, 1}}
      refute_received {:telixir_mtproto, ^session, {:auth_key, _result}}
    end

    test "-404s in a row are counted, and the backoff isn't reset by connecting" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          if conn.calls < 2,
            do: [{:raw, <<4::little-32, -404::little-32>>}, :close],
            else: [{:send, result(message, @nearest)}]
        end)

      session = start_session(dc, auth_key: auth, unknown_key: :ask)
      started = System.monotonic_time(:millisecond)
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}

      key_id = auth.auth_key.id
      assert_received {:telixir_mtproto, ^session, {:auth_key_unknown, ^key_id, 1}}
      assert_received {:telixir_mtproto, ^session, {:auth_key_unknown, ^key_id, 2}}
      # Backoffs of 1 s, then 2 s: the second connection didn't start the backoff over.
      assert System.monotonic_time(:millisecond) - started >= 3_000
    end

    test "forget_key/2 makes a new key on the next connection" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

      session = start_session(dc, auth_key: auth, rsa_keys: [FakeServer.rsa().public])
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}

      # A late call naming another key changes nothing.
      :ok = Session.forget_key(session, <<0::64>>)
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}
      refute_received {:telixir_mtproto, ^session, {:auth_key, _result}}

      :ok = Session.forget_key(session, auth.auth_key.id)
      assert Session.invoke(session, %{_: :"help.getNearestDc"}) == {:ok, @nearest}

      assert_received {:telixir_mtproto, ^session,
                       {:auth_key, %{auth_key: %Telixir.MTProto.AuthKey{}}}}
    end

    test "timing options are checked at start" do
      for opts <- [
            [keepalive: 80_000],
            [keepalive: 0],
            [keepalive: nil],
            [send_timeout: false],
            [send_timeout: :never]
          ] do
        assert_raise ArgumentError, fn ->
          Session.start_link([host: {127, 0, 0, 1}, dc: 2] ++ opts)
        end
      end
    end
  end

  describe "future salts" do
    test "asked for a keepalive after connecting; the valid one at once, the next when due" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

      now = System.os_time(:second)

      FakeDC.put_future_salts(dc, now, [
        %{valid_since: now - 10, valid_until: now + 3_600, salt: 7},
        %{valid_since: now + 1, valid_until: now + 7_200, salt: 8}
      ])

      session = start_session(dc, auth_key: auth, keepalive: 300)
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc, %{salt: <<1::64>>}}

      assert_receive {:fake_dc_salts, %{salt: <<1::64>>}}, 2_000
      assert eventually(fn -> request_salt(session) == <<7::little-64>> end)

      # 1 s to the next start, plus the 2 s margin; then it was the last known, so it asks again.
      assert_receive {:fake_dc_salts, %{salt: <<8::little-64>>}}, 5_000
      assert request_salt(session) == <<8::little-64>>
    end

    test "a bad_server_salt asks for the salts again at once" do
      session =
        start(fn message, conn ->
          case conn.calls do
            0 -> [{:send, bad_salt(message, 42)}]
            _resent -> [{:send, result(message, @nearest)}]
          end
        end)

      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc_salts, %{salt: <<42::little-64>>}}
    end

    test "an answer with no salt valid yet keeps the salt it has" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

      now = System.os_time(:second)

      FakeDC.put_future_salts(dc, now, [
        %{valid_since: now + 600, valid_until: now + 4_200, salt: 9}
      ])

      session = start_session(dc, auth_key: auth, keepalive: 300)
      assert_receive {:fake_dc_salts, _message}, 2_000
      Process.sleep(100)
      assert request_salt(session) == <<1::64>>
    end

    test "a server that never answers: the session keeps its salt and works; no retry storm" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

      FakeDC.answer_salts(dc, [:ignore])
      session = start_session(dc, auth_key: auth, keepalive: 300)

      assert_receive {:fake_dc_salts, _message}, 2_000
      refute_receive {:fake_dc_salts, _again}, 1_000
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert request_salt(session) == <<1::64>>
    end

    test "the request for salts itself gets bad_server_salt: asked again with the new salt" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn -> [{:send, result(message, @nearest)}] end)

      now = System.os_time(:second)
      FakeDC.answer_salts(dc, [{:bad_salt, 42}])

      FakeDC.put_future_salts(dc, now, [
        %{valid_since: now - 1, valid_until: now + 3_600, salt: 9}
      ])

      session = start_session(dc, auth_key: auth, keepalive: 300)

      assert_receive {:fake_dc_salts, %{salt: <<1::64>>}}, 2_000
      assert_receive {:fake_dc_salts, %{salt: <<42::little-64>>}}
      assert eventually(fn -> request_salt(session) == <<9::little-64>> end)
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc, %{salt: <<9::little-64>>}}
    end

    test "timer events: a switch applies in any state; a fetch waits for a connection" do
      data = Data.new(owner: self(), host: {127, 0, 0, 1}, auth_key: FakeDC.auth_result())
      next = {{:timeout, :salts}, 0, :fetch}

      for state <- [:disconnected, :handshake, :connected] do
        assert {:keep_state, switched, [^next]} =
                 Session.handle_event({:timeout, :salts}, {:switch, 9, next}, state, data)

        assert switched.salt == <<9::little-64>>
      end

      for state <- [:disconnected, :handshake] do
        assert Session.handle_event({:timeout, :salts}, :fetch, state, data) ==
                 :keep_state_and_data
      end
    end

    test "a reconnect asks again, with the salt the last answer gave" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, conn ->
          if conn.calls == 1, do: [:close], else: [{:send, result(message, @nearest)}]
        end)

      now = System.os_time(:second)

      FakeDC.put_future_salts(dc, now, [
        %{valid_since: now - 1, valid_until: now + 3_600, salt: 5}
      ])

      session = start_session(dc, auth_key: auth, keepalive: 300)

      assert_receive {:fake_dc_salts, _first}, 2_000
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
      assert_receive {:fake_dc_salts, %{salt: <<5::little-64>>}}, 5_000
    end
  end

  describe "keepalive" do
    test "a connection where nothing arrives, not even a pong, is left" do
      auth = FakeDC.auth_result()
      dc = FakeDC.start(auth.auth_key, fn _message, _conn -> [] end)
      session = start_session(dc, auth_key: auth, keepalive: 100)

      assert_receive {:telixir_mtproto, ^session, {:disconnected, {:socket, :timeout}}}, 2_000
    end

    test "a connection that answers its pings stays" do
      auth = FakeDC.auth_result()

      dc =
        FakeDC.start(auth.auth_key, fn message, _conn ->
          [{:send, FakeDC.encode(%{_: :pong, msg_id: message.msg_id, ping_id: 0})}]
        end)

      session = start_session(dc, auth_key: auth, keepalive: 100)

      # Several pings and pongs, and no reconnect.
      for _ping <- 1..3, do: assert_receive({:fake_dc, %{body: _ping_body}}, 1_000)
      refute_received {:telixir_mtproto, ^session, {:disconnected, _reason}}
    end
  end

  test "a server that stops answering the key exchange is left after the handshake timeout" do
    # Accepts the connection and never answers.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    session = start_session(%{port: port}, handshake_timeout: 200)
    {:ok, _socket} = :gen_tcp.accept(listen, 2_000)

    assert_receive {:telixir_mtproto, ^session, {:disconnected, :handshake_timeout}}, 2_000
  end

  test "ack deadline is not postponed by continuous traffic" do
    session = start(fn message, _conn -> [{:send, result(message, @nearest)}] end)

    task =
      Task.async(fn ->
        for _index <- 1..25 do
          assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
          Process.sleep(40)
        end
      end)

    assert_receive {:fake_dc, %{body: <<0x62D6B459::little-32, _rest::binary>>}}, 900
    Task.await(task)
  end

  test "a full ack batch flushes before its timer" do
    messages =
      for index <- 1..1024 do
        %{msg_id: 1001 + index * 2, seq_no: 1, body: FakeDC.encode(%{_: :msgs_ack, msg_ids: []})}
      end

    container = Service.container(messages)

    session =
      start(fn message, _conn ->
        [{:send, result(message, @nearest)}, {:send, container}]
      end)

    assert {:ok, @nearest} = Session.invoke(session, %{_: :"help.getNearestDc"})
    assert_receive {:fake_dc, %{body: <<0x62D6B459::little-32, _rest::binary>>}}, 300
    {_state, data} = :sys.get_state(session)
    assert data.acks == []
    assert data.ack_count == 0
  end

  test "expired requests are not replayed on reconnect" do
    session =
      start(fn message, conn ->
        if conn.calls == 0, do: [:close], else: [{:send, result(message, @nearest)}]
      end)

    request = %{_: :"help.getNearestDc"}

    try do
      assert {:error, %Error{reason: :timeout}} = Session.invoke(session, request, 50)
    catch
      :exit, {:timeout, _call} -> :ok
    end

    assert_receive {:fake_dc, %{body: body}}
    assert Api.decode!(body) == request
    assert {:ok, @nearest} = Session.invoke(session, request)
    assert_receive {:fake_dc, %{body: ^body}}
    refute_receive {:fake_dc, %{body: ^body}}, 50
    {_state, data} = :sys.get_state(session)
    assert data.pending == %{}
    assert data.queued == %{}
    assert data.callers == %{}
  end

  test "caller death removes an infinite-timeout request" do
    session = start(fn _message, _conn -> [] end)
    caller = spawn(fn -> Session.call(session, <<1, 2, 3, 4>>, :infinity) end)
    assert_receive {:fake_dc, _message}
    {_state, data} = :sys.get_state(session)
    assert map_size(data.pending) == 1
    Process.exit(caller, :kill)
    cleaned = await_empty(session)
    assert cleaned.pending == %{}
    assert cleaned.callers == %{}
  end

  test "request capacity is enforced and released after timeout" do
    auth = FakeDC.auth_result()
    dc = FakeDC.start(auth.auth_key, fn _message, _conn -> [] end)
    session = start_session(dc, auth_key: auth, max_pending: 1)

    task =
      Task.async(fn ->
        try do
          Session.call(session, <<1, 2, 3, 4>>, 200)
        catch
          :exit, {:timeout, _call} -> :timeout
        end
      end)

    assert_receive {:fake_dc, _message}
    assert {:error, %Error{reason: :overloaded}} = Session.call(session, <<5, 6, 7, 8>>)
    Task.await(task)
    data = await_empty(session)
    assert data.pending == %{}
  end

  test "status and inspect hide the auth key" do
    session = start(fn _message, _conn -> [] end)
    {:status, _pid, _module, items} = :sys.get_status(session)
    status = inspect(items)
    refute status =~ "key:"
    assert status =~ "Telixir.MTProto.Session.Data"
  end

  test "child_spec/1 and named sessions" do
    dc = FakeDC.start(nil, fn _message, _conn -> [] end)
    opts = [host: {127, 0, 0, 1}, port: dc.port, dc: 2, name: :named_session_test]
    assert %{id: Session, start: {Session, :start_link, [^opts]}} = Session.child_spec(opts)
    {:ok, pid} = Session.start_link(opts)
    assert Process.whereis(:named_session_test) == pid
  end

  defp await_empty(session, attempts \\ 100)

  defp await_empty(session, attempts) do
    {_state, data} = :sys.get_state(session)

    if map_size(data.callers) == 0 or attempts == 0 do
      data
    else
      Process.sleep(5)
      await_empty(session, attempts - 1)
    end
  end

  defp start(respond) do
    auth = FakeDC.auth_result()
    dc = FakeDC.start(auth.auth_key, respond)
    start_session(dc, auth_key: auth)
  end

  defp start_session(dc, opts) do
    {:ok, session} = Session.start_link([host: {127, 0, 0, 1}, port: dc.port, dc: 2] ++ opts)
    session
  end

  # Calls that reach the session together: it's suspended until they're all in its mailbox.
  defp together(session, bodies) do
    :ok = :sys.suspend(session)

    tasks =
      Enum.map(bodies, fn body -> Task.async(fn -> Session.call(session, body, 5_000) end) end)

    wait_mailbox(session, length(bodies), 200)
    :ok = :sys.resume(session)
    Task.await_many(tasks)
  end

  defp wait_mailbox(session, count, attempts) do
    {:message_queue_len, queued} = Process.info(session, :message_queue_len)

    if queued < count and attempts > 0 do
      Process.sleep(5)
      wait_mailbox(session, count, attempts - 1)
    end
  end

  # The salt the session's next request would carry.
  defp request_salt(session) do
    {_state, data} = :sys.get_state(session)
    data.salt
  end

  defp eventually(check, attempts \\ 50) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && eventually(check, attempts - 1)
    end
  end

  defp received do
    assert_receive {:fake_dc, message}
    message
  end

  defp call(session) do
    body = Api.encode(%{_: :"help.getNearestDc"})
    Session.call(session, body, 5_000)
  end

  defp result(message, object), do: FakeDC.rpc_result(message.msg_id, FakeDC.encode(object))

  # A service message of the client's, or nil for a request.
  defp question(message) do
    case Service.classify(message.body) do
      {:service, object} -> object
      _request -> nil
    end
  end

  defp held_answer do
    receive do
      {id, body} when is_integer(id) -> {id, body}
    after
      5_000 -> raise "the test sent no answer"
    end
  end

  defp detailed(message, answer_id) do
    FakeDC.encode(%{
      _: :msg_detailed_info,
      msg_id: message.msg_id,
      answer_msg_id: answer_id,
      bytes: 100,
      status: 0
    })
  end

  defp state_req(ids), do: FakeDC.encode(%{_: :msgs_state_req, msg_ids: ids})
  defp resend_req(ids), do: FakeDC.encode(%{_: :msg_resend_req, msg_ids: ids})

  defp data(session) do
    {_state, data} = :sys.get_state(session)
    data
  end

  defp bad_salt(message, salt) do
    FakeDC.encode(%{
      _: :bad_server_salt,
      bad_msg_id: message.msg_id,
      bad_msg_seqno: message.seq_no,
      error_code: 48,
      new_server_salt: salt
    })
  end

  defp bad_msg(message, code) do
    FakeDC.encode(%{
      _: :bad_msg_notification,
      bad_msg_id: message.msg_id,
      bad_msg_seqno: message.seq_no,
      error_code: code
    })
  end
end
