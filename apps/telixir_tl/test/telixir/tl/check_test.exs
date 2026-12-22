defmodule Telixir.TL.CheckTest do
  use ExUnit.Case, async: true

  doctest Telixir.TL.Check

  alias Telixir.TL.Api
  alias Telixir.TL.Check

  @peer %{_: :inputPeerSelf}

  test "a complete request with optional fields, nested objects and vectors is fine" do
    request = %{
      _: :"messages.sendMessage",
      peer: @peer,
      message: "hi",
      random_id: 1,
      silent: true,
      entities: [%{_: :messageEntityBold, offset: 0, length: 2}]
    }

    assert Check.check(Api, request) == :ok
  end

  test "unknown names, missing and unknown fields, at any depth" do
    assert Check.check(Api, %{_: :"messages.nope"}) ==
             {:error, "messages.nope isn't in the schema (layer #{Api.layer()})"}

    # nil counts as missing: the encoder can't send it.
    assert Check.check(Api, %{_: :"contacts.resolveUsername", username: nil}) ==
             {:error, "contacts.resolveUsername needs :username"}

    # A field nothing like a known one gets no suggestion.
    assert Check.check(Api, %{_: :"help.getNearestDc", zzz: 1}) ==
             {:error, "help.getNearestDc has no field :zzz"}

    entity = %{_: :messageEntityBold, offset: 0, lenght: 2}

    assert Check.check(Api, %{
             _: :"messages.sendMessage",
             peer: @peer,
             message: "hi",
             random_id: 1,
             entities: [entity]
           }) == {:error, "messageEntityBold has no field :lenght (did you mean :length?)"}
  end

  test "what isn't a TL object where one belongs" do
    request = Map.put(history(), :peer, %URI{})
    assert {:error, message} = Check.check(Api, request)
    assert message == "URI isn't a TL object (for a peer: Telixir.input_peer/3)"

    plain_map = Map.put(history(), :peer, %{user_id: 1})

    assert {:error, "[:user_id] isn't a TL object: a map needs its name under :_"} =
             Check.check(Api, plain_map)
  end

  test "a value that isn't a TL object where one belongs, named but never shown" do
    request = Map.put(history(), :peer, "@ana")

    assert Check.check(Api, request) ==
             {:error,
              "messages.getHistory :peer needs a TL object, an InputPeer (Telixir.input_peer/3)"}

    password = %{_: :"auth.checkPassword", password: "s3cret-pw"}
    assert {:error, message} = Check.check(Api, password)

    assert message ==
             "auth.checkPassword :password needs a TL object (a map with its name under :_)"

    refute message =~ "s3cret"

    assert {:error, "messages.getMessages :id needs a list of TL objects"} =
             Check.check(Api, %{_: :"messages.getMessages", id: [1, 2]})

    assert {:error, "[] isn't a TL object: a map needs its name under :_"} =
             Check.check(Api, Map.put(history(), :peer, %{}))
  end

  test "keys that aren't atoms, names that aren't atoms, flag words given anyway" do
    request = %{"x" => 1, _: :"messages.getMessages", id: [%{_: :inputMessageID, id: 1}]}

    assert {:error, ~s(messages.getMessages has no field "x")} =
             Check.check(Api, request)

    assert {:error, "a TL object's name under :_ is an atom" <> _rest} =
             Check.check(Api, %{_: "help.getConfig"})

    # The encoder computes flag words, and ignores them if given.
    dialogs = %{
      _: :"messages.getDialogs",
      flags: 0,
      offset_date: 0,
      offset_id: 0,
      offset_peer: %{_: :inputPeerEmpty},
      limit: 1,
      hash: 0
    }

    assert Check.check(Api, dialogs) == :ok
  end

  test "the MTProto schema, which has no layer" do
    assert Check.check(Telixir.TL.MTProto, %{_: :pong, msg_id: 1, ping_id: 2}) == :ok

    assert Check.check(Telixir.TL.MTProto, %{_: :nope}) ==
             {:error, "nope isn't in the schema (layer n/a)"}
  end

  defp history do
    %{
      _: :"messages.getHistory",
      peer: @peer,
      offset_id: 0,
      offset_date: 0,
      add_offset: 0,
      limit: 10,
      max_id: 0,
      min_id: 0,
      hash: 0
    }
  end
end
