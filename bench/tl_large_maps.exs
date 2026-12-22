# What decoding the large constructors costs (message, user, channel, channelFull): time
# per object, and the decoded map's size in words, for sparse objects (what most of them
# look like) and dense ones (most optional fields set). Plus a page of 100 messages with
# their 100 users, as messages.getHistory answers.
#
#     mix run bench/tl_large_maps.exs
#
# Timed with compiled loops, best of 11 rounds: Benchee's timer on Windows is too coarse
# for a microsecond. Runs on both shapes of the objects (a key per flag, or a :flags list),
# so the same script measures the code before and after the change.
Code.ensure_loaded!(TL)
grouped? = function_exported?(TL, :flag?, 2)

# The same wire bytes either way: the flags as a list, or as a key each.
with_flags = fn map, flags ->
  if grouped?,
    do: Map.put(map, :flags, flags),
    else: Map.merge(map, Map.new(flags, &{&1, true}))
end

peer = %{_: :peerUser, user_id: 1_001}

message = fn id, dense? ->
  base = %{
    _: :message,
    id: id,
    peer_id: peer,
    from_id: %{_: :peerUser, user_id: 42},
    date: 1_765_000_000 + id,
    message: "A short message text, #{id}"
  }

  if dense?,
    do:
      base
      |> Map.merge(%{
        views: 120,
        forwards: 3,
        edit_date: 1_765_000_100,
        post_author: "Ana",
        grouped_id: 77,
        reply_to: %{_: :messageReplyHeader, reply_to_msg_id: id - 1},
        entities: [%{_: :messageEntityBold, offset: 0, length: 5}],
        ttl_period: 86_400
      })
      |> with_flags.([:out, :mentioned, :silent, :post, :pinned, :noforwards]),
    else: with_flags.(base, [])
end

user = fn id, dense? ->
  base = %{
    _: :user,
    id: 1_000 + id,
    access_hash: 9_000_000 + id,
    first_name: "Name #{id}",
    username: "user_#{id}"
  }

  if dense?,
    do:
      base
      |> Map.merge(%{
        last_name: "Last",
        phone: "31612345678",
        status: %{_: :userStatusRecently, by_me: false},
        lang_code: "nl",
        stories_max_id: %{_: :recentStory, live: false, max_id: 4},
        color: %{_: :peerColor, color: 3, background_emoji_id: nil}
      })
      |> with_flags.([:contact, :mutual_contact, :verified, :premium]),
    else: with_flags.(base, [])
end

channel = fn dense? ->
  base = %{
    _: :channel,
    id: 5,
    access_hash: 50,
    title: "Listings",
    photo: %{_: :chatPhotoEmpty},
    date: 1_765_000_000
  }

  if dense?,
    do:
      base
      |> Map.merge(%{username: "listings", participants_count: 12_000, level: 3})
      |> with_flags.([:broadcast, :verified, :signatures, :has_link, :join_to_send]),
    else: with_flags.(base, [:broadcast])
end

encode = fn object -> object |> Telixir.TL.Api.encode() |> IO.iodata_to_binary() end

page =
  encode.(%{
    _: :"messages.messages",
    messages: Enum.map(1..100, &message.(&1, false)),
    topics: [],
    chats: [],
    users: Enum.map(1..100, &user.(&1, false))
  })

inputs = [
  {"message, sparse", encode.(message.(9, false)), 20_000},
  {"message, dense", encode.(message.(9, true)), 20_000},
  {"user, sparse", encode.(user.(1, false)), 20_000},
  {"user, dense", encode.(user.(1, true)), 20_000},
  {"channel, sparse", encode.(channel.(false)), 20_000},
  {"channel, dense", encode.(channel.(true)), 20_000},
  {"page: 100 messages + 100 users", page, 200}
]

defmodule Bench.Loop do
  def run(_binary, 0), do: :ok

  def run(binary, n) do
    _ = Telixir.TL.Api.decode!(binary)
    run(binary, n - 1)
  end
end

IO.puts("shape: #{if grouped?, do: ":flags list", else: "a key per flag"}")
IO.puts(String.pad_trailing("input", 34) <> String.pad_leading("ns/decode", 12) <> String.pad_leading("words", 10))

for {name, binary, n} <- inputs do
  Bench.Loop.run(binary, div(n, 4))

  best =
    Enum.min(for _round <- 1..11, do: elem(:timer.tc(Bench.Loop, :run, [binary, n], :nanosecond), 0))

  words = :erts_debug.flat_size(Telixir.TL.Api.decode!(binary))
  line = String.pad_trailing(name, 34) <> String.pad_leading("#{div(best, n)}", 12)
  IO.puts(line <> String.pad_leading("#{words}", 10))
end
