defmodule Telixir.TL.GroupedFlagsTest do
  use ExUnit.Case, async: true

  alias Telixir.TL.Api
  alias Telixir.TL.Check
  alias Telixir.TL.Schema
  alias Telixir.TL.Schema.Codegen

  doctest Telixir.TL

  @schema Path.expand("../../../schema/telegram_api.tl", __DIR__)
  @grouped [:channel, :channelFull, :config, :message, :starsTransaction, :user, :userFull]

  defp combinators do
    names = MapSet.new(Api.__names__())

    @schema
    |> File.read!()
    |> Schema.parse!()
    |> Enum.filter(&MapSet.member?(names, Codegen.atom(&1.name)))
  end

  defp round_trip(object) do
    object
    |> Api.encode()
    |> IO.iodata_to_binary()
    |> Api.decode!()
  end

  test "only the constructors past 32 keys group their flags; grouped, 4 of them still pass it" do
    grouped = for c <- combinators(), Codegen.grouped?(c), do: Codegen.atom(c.name)
    templated = for c <- combinators(), Codegen.templated?(c), do: Codegen.atom(c.name)

    assert Enum.sort(grouped) == @grouped
    assert Enum.sort(templated) == [:channelFull, :config, :message, :userFull]
  end

  test "a user decodes to a flat map, with its flags in schema order" do
    user = %{_: :user, id: 7, first_name: "Ana", flags: [:premium, :contact]}
    decoded = round_trip(user)

    assert decoded.flags == [:contact, :premium]
    assert map_size(decoded) <= 32
    refute Map.has_key?(decoded, :premium)
    assert %{id: 7, first_name: "Ana", last_name: nil, username: nil} = decoded
  end

  test "flags from both flag words, given in any order, come back in schema order" do
    given = [:contact_require_premium, :premium, :stories_hidden, :contact, :bot_can_edit]
    decoded = round_trip(%{_: :user, id: 7, flags: given})

    assert decoded.flags == [
             :contact,
             :premium,
             :bot_can_edit,
             :stories_hidden,
             :contact_require_premium
           ]

    assert round_trip(%{_: :user, id: 7, flags: [:stories_hidden]}).flags == [:stories_hidden]
  end

  # (The round-trip property covers every grouped constructor with random flags.)
  test "each flag of user, channel and message on its own, then all of them together" do
    bases = [
      %{_: :user, id: 7},
      %{_: :channel, id: 5, title: "t", photo: %{_: :chatPhotoEmpty}, date: 0},
      %{_: :message, id: 1, peer_id: %{_: :peerUser, user_id: 2}, date: 0, message: ""}
    ]

    for %{_: name} = base <- bases do
      flags = alone_flags(name)

      for flag <- flags do
        assert round_trip(Map.put(base, :flags, [flag])).flags == [flag], "#{name} #{flag}"
      end

      assert round_trip(Map.put(base, :flags, flags)).flags == flags, "#{name}"
    end
  end

  # The flag-only fields of `name` whose bit no other field uses: `bot` shares its bit with
  # `bot_info_version`, so one can't be encoded without the other.
  defp alone_flags(name) do
    %{params: params} = Enum.find(combinators(), &(Codegen.atom(&1.name) == name))
    shared = for %{flag: {_word, _bit} = flag, type: type} <- params, type != true, do: flag

    for %{type: true, flag: flag, name: flag_name} <- params,
        flag not in shared,
        do: Codegen.atom(flag_name)
  end

  test "no flags is an empty list, on a flat and on a templated constructor" do
    assert round_trip(%{_: :user, id: 7}).flags == []

    assert round_trip(%{
             _: :message,
             id: 1,
             peer_id: %{_: :peerUser, user_id: 2},
             date: 0,
             message: ""
           }).flags == []
  end

  test "a message keeps every key: present fields, nil for absent ones, and its flags" do
    message = %{
      _: :message,
      id: 9,
      peer_id: %{_: :peerUser, user_id: 2},
      date: 5,
      message: "hi",
      views: 3,
      # views and forwards share a flag: one without the other can't be encoded.
      forwards: 0,
      flags: [:silent, :out]
    }

    decoded = round_trip(message)

    keys =
      combinators()
      |> Enum.find(&(&1.name == "message"))
      |> field_keys()
      |> Enum.sort()

    sorted =
      decoded
      |> Map.keys()
      |> Enum.sort()

    assert sorted == keys

    assert %{id: 9, date: 5, message: "hi", views: 3, forwards: 0, edit_date: nil, media: nil} =
             decoded

    assert decoded.flags == [:out, :silent]
  end

  test "a flag the constructor doesn't have raises, naming the flag but no value" do
    error =
      assert_raise ArgumentError, fn ->
        Api.encode(%{_: :user, id: 7, phone: "+31 6 1234", flags: [:bott]})
      end

    assert error.message == "user has no flag :bott"
  end

  test "requests and small constructors keep a key per flag" do
    request = %{
      _: :"messages.sendMessage",
      peer: %{_: :inputPeerSelf},
      message: "x",
      random_id: 1,
      silent: true
    }

    assert Check.check(Api, request) == :ok

    media = %{_: :messageMediaPhoto, spoiler: true, photo: nil, ttl_seconds: nil, video: nil}
    assert %{spoiler: true, video: nil} = round_trip(media)
  end

  test "Telixir.TL.Check takes :flags on a grouped constructor and refuses the flag as its own key" do
    assert Check.check(Api, %{
             _: :user,
             id: 1,
             flags: [:bot],
             bot_info_version: 1
           }) == :ok

    assert Check.check(Api, %{_: :user, id: 1, bot: true}) ==
             {:error, "user has no field :bot"}
  end

  # `_`, `flags`, and every field that isn't a flag word or a `true`.
  defp field_keys(combinator) do
    kept = for p <- combinator.params, p.type not in [:flags, true], do: Codegen.atom(p.name)
    [:_, :flags | kept]
  end
end
