# What inflating a gzip_packed answer costs (Telixir.TL.Binary.gunzip!/2): a page of history as
# Telegram sends it compressed (18 KB inflated), a 1 MB payload, and the whole decode of the
# compressed page (inflate, then decode).
#
#     mix run bench/tl_gunzip.exs
#
# Timed with compiled loops, best of 11 rounds: Benchee's timer on Windows is too coarse for
# tens of microseconds.
message = fn id ->
  %{
    _: :message,
    id: id,
    peer_id: %{_: :peerChannel, channel_id: 5},
    from_id: %{_: :peerUser, user_id: 1_000 + rem(id, 20)},
    date: 1_765_000_000 + id,
    message: "Listing #{id}: 3 rooms, 85 m2, near the station. Call for a viewing this week.",
    entities: [
      %{_: :messageEntityBold, offset: 0, length: 7},
      %{_: :messageEntityUrl, offset: 20, length: 10}
    ],
    views: 120 + id,
    forwards: 2,
    edit_date: 1_765_000_100 + id,
    flags: [:post]
  }
end

user = fn id ->
  %{
    _: :user,
    id: 1_000 + id,
    access_hash: 9_000_000 + id,
    first_name: "Name #{id}",
    last_name: "Last",
    username: "user_#{id}",
    flags: [:contact]
  }
end

page =
  %{
    _: :"messages.channelMessages",
    pts: 100,
    count: 100,
    offset_id_offset: nil,
    messages: Enum.map(1..100, message),
    topics: [],
    chats: [],
    users: Enum.map(1..20, user)
  }
  |> Telixir.TL.Api.encode()
  |> IO.iodata_to_binary()

packed = :zlib.gzip(page)
big = :binary.copy(page, 58)
big_packed = :zlib.gzip(big)

gzip_packed =
  IO.iodata_to_binary([<<0x3072CFA1::little-32>>, Telixir.TL.Binary.encode_string(packed)])

IO.puts("page #{byte_size(page)} B (gzip #{byte_size(packed)} B), big #{byte_size(big)} B")

defmodule Bench.Gunzip do
  def run(_fun, 0), do: :ok

  def run(fun, n) do
    _ = fun.()
    run(fun, n - 1)
  end

  def best(fun, n) do
    run(fun, div(n, 4))
    rounds = for _round <- 1..11, do: elem(:timer.tc(__MODULE__, :run, [fun, n], :nanosecond), 0)
    div(Enum.min(rounds), n)
  end
end

inputs = [
  {"gunzip! page (18 KB)", fn -> Telixir.TL.Binary.gunzip!(packed) end, 2_000},
  {"gunzip! 1 MB", fn -> Telixir.TL.Binary.gunzip!(big_packed) end, 50},
  {"decode the packed page", fn -> Telixir.TL.Api.decode!(gzip_packed) end, 1_000}
]

for {name, fun, n} <- inputs do
  IO.puts(String.pad_trailing(name, 26) <> String.pad_leading("#{Bench.Gunzip.best(fun, n)} ns", 14))
end
