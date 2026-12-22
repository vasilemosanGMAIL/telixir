# Small optimisations, each against a copy of the code it replaced.
#
#     mix run bench/small_items.exs
#
#   * `Telixir.Message.command/1`, binary matching against the regex version.
#   * `Telixir.MTProto.Session.Seen`, ids kept as offsets from the first one against the ids
#     themselves (bignums), with real server message ids (Unix time << 32).
#   * Building a page of 100 messages (history, dialogs) with users and chats indexed
#     once (`Telixir.Message.index_entities/1`) against searching the lists for each message.
#
# MTProxy padding is in `bench/transport.exs`, and the peer cache in `bench/peers.exs`.

defmodule Bench.SmallItems.RegexCommand do
  @moduledoc false
  # Telixir.Message.command/1 as it was, with a regex.
  def command(%{text: "/" <> rest}) do
    [head | args] = String.split(rest, [" ", "\n"], parts: 2)
    [name | _bot] = String.split(head, "@", parts: 2)
    arguments = Enum.join(args)
    if Regex.match?(~r/^[A-Za-z0-9_]{1,32}$/, name), do: {name, String.trim(arguments)}
  end

  def command(_message), do: nil
end

defmodule Bench.SmallItems.BignumSeen do
  @moduledoc false
  # Telixir.MTProto.Session.Seen as it was: the ids themselves.
  @keep 256
  @trim 2 * @keep

  def check(nil, id), do: {:new, {1, nil, [id]}}
  def check({_count, floor, _ids}, id) when floor != nil and id <= floor, do: :seen

  def check({count, floor, [newest | _older] = ids}, id) when id > newest,
    do: {:new, trim(count + 1, floor, [id | ids])}

  def check({count, floor, ids}, id) do
    case insert(ids, id, []) do
      :seen -> :seen
      inserted -> {:new, trim(count + 1, floor, inserted)}
    end
  end

  defp insert([id | _older], id, _newer), do: :seen

  defp insert([higher | older], id, newer) when higher > id,
    do: insert(older, id, [higher | newer])

  defp insert(older, id, newer), do: :lists.reverse(newer, [id | older])

  defp trim(@trim, _floor, ids) do
    {kept, [floor | _cut]} = :lists.split(@keep, ids)
    {@keep, floor, kept}
  end

  defp trim(count, floor, ids), do: {count, floor, ids}
end

alias Bench.SmallItems.BignumSeen
alias Bench.SmallItems.RegexCommand
alias Telixir.MTProto.Session.Seen

# R4: what a bot gets, commands and plain text alike.
texts = [
  "/start",
  "/offer@listings_bot 3 rooms in Utrecht",
  "/search\nflat, 2 rooms, max 1500",
  "hello, is the flat still available?",
  "/not-a-command",
  "/" <> String.duplicate("x", 40)
]

messages = for text <- texts, do: %Telixir.Message{id: 1, chat_id: 7, text: text}

# P7: 1,000 increasing server ids, from a full window.
first = 1_765_000_000 * 4_294_967_296 + 1
ids = for step <- 1..1000, do: first + 4096 * step
start_ids = for step <- 0..255, do: first - 4096 * (256 - step)
fill = fn module -> Enum.reduce(start_ids, nil, &elem(module.check(&2, &1), 1)) end
full_new = fill.(Seen)
full_old = fill.(BignumSeen)
check_all = fn module, full -> Enum.reduce(ids, full, &elem(module.check(&2, &1), 1)) end

IO.puts(
  "P7 window of 512 ids, bytes: bignums #{:erts_debug.flat_size(check_all.(BignumSeen, full_old)) * 8}, " <>
    "offsets #{:erts_debug.flat_size(check_all.(Seen, full_new)) * 8} " <>
    "(after 1,000 more ids; the window holds 256 to 511)"
)

# Q2/Q7: a page of 100 messages from 20 people in 5 groups, as messages.getHistory or
# messages.getDialogs returns it.
users =
  for id <- 1..20,
      do: %{_: :user, id: id, access_hash: id, first_name: "User #{id}", username: "user#{id}"}

chats =
  for id <- 1..5,
      do: %{
        _: :channel,
        id: 1000 + id,
        access_hash: id,
        title: "Group #{id}",
        photo: %{_: :chatPhotoEmpty},
        date: 1
      }

raw =
  for id <- 1..100 do
    %{
      _: :message,
      id: id,
      peer_id: %{_: :peerChannel, channel_id: 1000 + rem(id, 5) + 1},
      from_id: %{_: :peerUser, user_id: rem(id, 20) + 1},
      date: 1_765_000_000 + id,
      message: "message #{id}"
    }
  end

# Through the TL codec, so the maps have every field, as decoded results do.
decoded = fn object -> object |> Telixir.TL.Api.encode() |> IO.iodata_to_binary() |> Telixir.TL.Api.decode!() end
page = %{users: Enum.map(users, decoded), chats: Enum.map(chats, decoded)}
raw = Enum.map(raw, decoded)

build = fn entities -> Enum.map(raw, &Telixir.Message.from_tl(&1, entities, :client)) end

Benchee.run(
  %{
    "R4 previous: regex command, 6 texts x 1000" => fn ->
      for _round <- 1..1000, message <- messages, do: RegexCommand.command(message)
    end,
    "R4 now: binary command, 6 texts x 1000" => fn ->
      for _round <- 1..1000, message <- messages, do: Telixir.Message.command(message)
    end,
    "P7 previous: seen check, bignum ids, 1000 ids" => fn -> check_all.(BignumSeen, full_old) end,
    "P7 now: seen check, offsets, 1000 ids" => fn -> check_all.(Seen, full_new) end,
    "Q2 previous: page of 100, lists searched per message" => fn -> build.(page) end,
    "Q2 now: page of 100, entities indexed once" => fn ->
      build.(Telixir.Message.index_entities(page))
    end
  },
  time: 3,
  memory_time: 1,
  reduction_time: 1,
  warmup: 1,
  print: [fast_warning: false]
)
