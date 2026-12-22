defmodule Telixir.Test.Fake.Groups do
  @moduledoc """
  Groups as a test sees them, in the test's process: who is in a group, as `Telixir.Member`,
  and users joining and leaving, pushed to the client as Telegram pushes member updates. `fake` is any map with the fake's `client` and `server`.
  """

  alias Telixir.Test.Fake.Members
  alias Telixir.Test.Fake.Objects
  alias Telixir.Test.Fake.Server
  alias Telixir.Test.Fake.Telegram

  @doc """
  `user` joins group `chat_id` (Bot API style), added by `by` (default themselves); the
  client gets the member update. Returns the new `Telixir.Member`.
  """
  @spec join(map(), term(), integer(), term()) :: Telixir.Member.t()
  def join(fake, user, chat_id, by) do
    change(fake, {user, chat_id, by}, fn state, joining, actor ->
      case Members.get(state, chat_id, joining.id) do
        %{status: :banned} ->
          raise ArgumentError, "Telixir.Test.Fake.join/4: the user is banned there"

        nil ->
          Members.record(:member, actor.id, [])

        record ->
          record
      end
    end)

    %Telixir.Member{} = member(fake, chat_id, user)
  end

  @doc "`user` leaves group `chat_id`; the client gets the member update."
  @spec leave(map(), term(), integer()) :: :ok
  def leave(fake, user, chat_id) do
    change(fake, {user, chat_id, user}, fn _state, _leaving, _actor -> nil end)
    :ok
  end

  defp change(%{server: server}, {user, chat_id, by}, new) do
    Server.update(server, fn state ->
      {_group, known} = group(state, chat_id)
      {changed, found} = Telegram.user(known, key(user))
      {actor, both} = Telegram.user(found, key(by))
      record = new.(both, changed, actor)
      {updates, next} = Members.change(both, {chat_id, changed.id}, record, actor.id)
      {:ok, if(updates, do: [updates], else: []), next}
    end)
  end

  @doc "`user`'s place in group `chat_id`, as a `Telixir.Member`, or `nil` when they aren't in it."
  @spec member(map(), integer(), term()) :: Telixir.Member.t() | nil
  def member(%{server: server}, chat_id, user) do
    state = Server.state(server)
    {found, known} = Telegram.user(state, key(user))

    case Members.get(known, chat_id, found.id) do
      nil ->
        nil

      record ->
        participant = Members.participant(chat_id, found.id, record)
        users = Members.users(known, [found.id, record.by])
        by_id = Map.new(users, &{&1.id, tg_user(&1)})

        participant
        |> Objects.full()
        |> Telixir.Member.from_tl(chat_id, by_id)
    end
  end

  defp tg_user(tl) do
    tl
    |> Objects.full()
    |> Telixir.User.from_tl()
  end

  defp group(state, chat_id) do
    if chat_id < -1_000_000_000_000,
      do: Telegram.supergroup(state, chat_id),
      else: Telegram.group(state, chat_id)
  end

  defp key(%Telixir.User{id: id}), do: id
  defp key(user), do: user
end
