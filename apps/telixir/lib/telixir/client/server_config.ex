defmodule Telixir.Client.ServerConfig do
  @moduledoc """
  Keeps one client's `help.getConfig` fresh: the addresses its sessions fall back to, and those
  of DCs it hasn't talked to yet.

  The config is asked for again:

    * when it expires (`expires`), and not at the same moment for every account: up to 10
      minutes later, at random;
    * within 30 seconds of `updateConfig` or `updateDcOptions`, which the server may send to
      every account at once. The addresses in `updateDcOptions` are used right away: they
      replace those of the DCs it names. Telegram's docs don't say whether that list is
      complete, so the other DCs keep theirs, and the config that follows settles it.

  Never more than once a minute, however many updates ask for it. While it fails, the client
  works with the config it has, and asks again after 1, 2, 4... minutes, up to an hour, or
  later if the server says so (`FLOOD_WAIT`).

  A connection that works isn't dropped for a new address: new ones are for the next time
  connecting fails, and for sessions started later.

  `t:t/0` is the schedule, plain data with the clock passed in; the other functions work on
  `Telixir.Client.Client`'s state.
  """

  alias Telixir.Client.Connection
  alias Telixir.Client.DC
  alias Telixir.MTProto.Session

  @second 1_000
  @minute 60 * @second
  @hour 60 * @minute
  @day 24 * @hour

  # For a config without a usable `expires`.
  @default_life @hour
  @expiry_spread 10 * @minute
  @change_spread 30 * @second

  defstruct timer: nil, due: nil, task: nil, asked_at: nil, failures: 0

  @typedoc "When the config is asked for next (monotonic ms), and the request on its way."
  @type t :: %__MODULE__{
          timer: reference() | nil,
          due: integer() | nil,
          task: reference() | nil,
          asked_at: integer() | nil,
          failures: non_neg_integer()
        }

  @typedoc "`Telixir.Client.Client` state."
  @type state :: Connection.state()

  @doc "Takes a new config: its addresses go to the running sessions, and its expiry is noted."
  @spec taken(state(), map()) :: state()
  def taken(state, config) do
    refresh = %{state.refresh | failures: 0, asked_at: state.refresh.asked_at || now()}
    next = arm(refresh, life(config) + random(@expiry_spread))
    use_addresses(%{state | tl_config: config, refresh: next})
  end

  @doc "`updateConfig` arrived: asks for the config soon."
  @spec changed(state()) :: state()
  def changed(state) do
    delay = max(random(@change_spread), left_to_wait(state.refresh, now()))
    %{state | refresh: arm(state.refresh, delay)}
  end

  @doc "`updateDcOptions` arrived: uses its addresses now, and asks for the config soon."
  @spec changed(state(), [map()]) :: state()
  def changed(%{tl_config: nil} = state, _options), do: changed(state)

  def changed(state, options) do
    merged = merge(state.tl_config, options)
    next = use_addresses(%{state | tl_config: merged})
    changed(next)
  end

  @doc """
  Asks for the config from a task, whose result comes to the client as a task reply. Not while
  `initConnection` is on its way: it brings the config too.
  """
  @spec ask(state()) :: state()
  def ask(%{init: nil, refresh: %{task: nil}} = state) do
    session = state.session
    task = Task.async(fn -> request(session) end)
    refresh = %{state.refresh | timer: nil, due: nil, task: task.ref, asked_at: now()}
    %{state | refresh: refresh}
  end

  def ask(state), do: %{state | refresh: arm(%{state.refresh | timer: nil, due: nil}, @minute)}

  @doc "The answer to `ask/1`."
  @spec answered(state(), {:ok, map()} | {:error, term()}) :: state()
  def answered(state, {:ok, config}), do: taken(asked(state), config)

  def answered(state, {:error, reason}) do
    failures = state.refresh.failures + 1
    refresh = %{asked(state).refresh | failures: failures}
    %{state | refresh: arm(refresh, retry_delay(failures, reason) + random(@minute))}
  end

  defp asked(state), do: %{state | refresh: %{state.refresh | task: nil}}

  @doc """
  How long to wait after the `failures`th failure in a row, in ms.

  ## Examples

      iex> for failures <- [1, 2, 3, 20], do: Telixir.Client.ServerConfig.retry_delay(failures, :timeout)
      [60_000, 120_000, 240_000, 3_600_000]
      iex> Telixir.Client.ServerConfig.retry_delay(1, %{reason: {:rpc, 420, "FLOOD_WAIT_600"}})
      600_000

  """
  @spec retry_delay(pos_integer(), term()) :: pos_integer()
  def retry_delay(failures, reason) do
    backoff = @minute * Integer.pow(2, min(failures, 7) - 1)
    max(min(backoff, @hour), flood_wait(reason))
  end

  defp flood_wait(%{reason: {:rpc, 420, "FLOOD_WAIT_" <> seconds}}) do
    case Integer.parse(seconds) do
      {seconds, ""} -> seconds * @second
      _other -> 0
    end
  end

  defp flood_wait(_reason), do: 0

  @doc """
  How long `config` stays valid, in ms, by the server's own clock (its `date`): between a
  minute and a day, or an hour when it doesn't say.

  ## Examples

      iex> Telixir.Client.ServerConfig.life(%{date: 1_000, expires: 4_600})
      3_600_000
      iex> Telixir.Client.ServerConfig.life(%{date: 1_000, expires: 1_001})
      60_000
      iex> Telixir.Client.ServerConfig.life(%{date: 0, expires: 0})
      3_600_000

  """
  @spec life(map()) :: pos_integer()
  def life(%{date: date, expires: expires})
      when is_integer(date) and is_integer(expires) and expires > date do
    life = max((expires - date) * @second, @minute)
    min(life, @day)
  end

  def life(_config), do: @default_life

  @doc """
  `config` with the addresses of `options` (`updateDcOptions`) for the DCs they name.

  ## Examples

      iex> config = %{dc_options: [%{id: 1, port: 80}, %{id: 2, port: 80}]}
      iex> Telixir.Client.ServerConfig.merge(config, [%{id: 2, port: 443}])
      %{dc_options: [%{id: 2, port: 443}, %{id: 1, port: 80}]}

  """
  @spec merge(map(), [map()]) :: map()
  def merge(config, options) do
    named = MapSet.new(options, & &1.id)
    kept = Enum.reject(config.dc_options, &MapSet.member?(named, &1.id))
    %{config | dc_options: options ++ kept}
  end

  # At least a minute between requests, whatever asks for them.
  defp left_to_wait(%{asked_at: nil}, _now), do: 0
  defp left_to_wait(%{asked_at: asked_at}, now), do: max(asked_at + @minute - now, 0)

  # The sooner of the two wins: an expiry doesn't put off a change the server announced.
  defp arm(refresh, delay) do
    due = now() + delay

    if is_nil(refresh.due) or due < refresh.due do
      _left = refresh.timer && Process.cancel_timer(refresh.timer)
      %{refresh | timer: Process.send_after(self(), :refresh_config, delay), due: due}
    else
      refresh
    end
  end

  # The session drops the address it's using from the list.
  defp use_addresses(state) do
    :ok = Session.set_fallbacks(state.session, Connection.addresses(state, state.data.dc))

    for {dc_id, entry} <- state.dc_sessions do
      :ok = Session.set_fallbacks(entry.session, session_addresses(state, dc_id, entry))
    end

    state
  end

  defp session_addresses(state, dc_id, %{cdn?: true}),
    do: DC.cdn_addresses(state.tl_config, dc_id, state.config.obfuscated)

  defp session_addresses(state, dc_id, _entry), do: Connection.addresses(state, dc_id)

  # The session can stop under the request (a move to another DC): that's a failed refresh.
  defp request(session) do
    Session.invoke(session, %{_: :"help.getConfig"})
  catch
    :exit, _gone -> {:error, :no_session}
  end

  defp random(limit), do: :rand.uniform(limit)

  defp now, do: System.monotonic_time(:millisecond)
end
