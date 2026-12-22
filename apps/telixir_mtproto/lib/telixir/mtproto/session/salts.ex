defmodule Telixir.MTProto.Session.Salts do
  @moduledoc """
  The server salts to come, for `Telixir.MTProto.Session`: it asks for them (`get_future_salts`) a
  keepalive interval after each connection, and switches to each salt when it becomes valid. A salt lasts about an
  hour. Without this, the first message after a salt runs out comes back as
  `bad_server_salt`, and the requests sent meanwhile go out again: a round trip lost on
  each, every hour.

  The plan lives in one `:gen_statem` timer, `{:timeout, :salts}`, whose content is the next
  salt and the ones after it: no field in `Telixir.MTProto.Session.Data`, whose 32 keys keep it a flat
  map, and nothing on the send path, which reads `Data.salt` as before.

  Times come from the answer itself: a switch fires `valid_since - now` seconds after the
  answer arrives (`now` is the server's clock), plus `@margin`. The answer took some time to
  arrive, so the server's clock is already past `now` when the timer starts: the switch can
  only be late, never early. A late switch costs nothing, since the server still accepts
  the previous salt for a while.
  """

  @typedoc "A `future_salt`, as decoded."
  @type salt :: %{valid_since: integer(), valid_until: integer(), salt: integer()}

  @typedoc """
  What the `{:timeout, :salts}` timer does when it fires: ask for salts, or switch to `salt`
  and start `next`, the timer of the step after (built with the plan, so the session needs
  nothing else to carry it out).
  """
  @type event :: :fetch | {:switch, integer(), :gen_statem.action()}

  # A switch waits this much past the salt's start, in ms.
  @margin 2_000

  @doc """
  From a `future_salts` answer (`now` the server's time, in seconds): the salt to use now, if
  one is valid, and the timer for the next step. Each switch carries the timer of the one
  after; after the last salt known, it asks for more.

      iex> salts = [
      ...>   %{valid_since: 100, valid_until: 3_700, salt: 1},
      ...>   %{valid_since: 1_900, valid_until: 5_500, salt: 2}
      ...> ]
      iex> Telixir.MTProto.Session.Salts.plan(1_000, salts)
      {1, [{{:timeout, :salts}, 902_000, {:switch, 2, {{:timeout, :salts}, 0, :fetch}}}]}
  """
  @spec plan(integer(), [salt()]) :: {integer() | nil, [:gen_statem.action()]}
  def plan(now, salts) do
    sorted = Enum.sort_by(salts, & &1.valid_since)
    {started, coming} = Enum.split_with(sorted, &(&1.valid_since <= now))
    current = current(started, now)
    {current && current.salt, [first_timer(now, current, coming)]}
  end

  @doc "A timer that asks for salts after `ms`."
  @spec fetch(non_neg_integer()) :: :gen_statem.action()
  def fetch(ms), do: {{:timeout, :salts}, ms, :fetch}

  # The valid salt that started last.
  defp current(started, now) do
    started
    |> Enum.filter(&(&1.valid_until > now))
    |> List.last()
  end

  defp first_timer(now, _current, [next | rest]),
    do: switch(next, seconds(next.valid_since - now) + @margin, rest)

  # No salt to come: ask again a minute before the current one ends, or in an hour when the
  # answer had none valid either (a server shouldn't send that).
  defp first_timer(now, %{valid_until: until}, []), do: fetch(seconds(max(until - now - 60, 0)))
  defp first_timer(_now, nil, []), do: fetch(3_600_000)

  defp switch(salt, ms, rest),
    do: {{:timeout, :salts}, ms, {:switch, salt.salt, chain(salt, rest)}}

  # The timer after switching to `salt`: the next switch, or a request for more.
  defp chain(_salt, []), do: fetch(0)

  defp chain(salt, [next | rest]),
    do: switch(next, seconds(next.valid_since - salt.valid_since), rest)

  defp seconds(seconds), do: max(seconds, 0) * 1_000
end
