defmodule Telixir.Test.TimeProfile do
  @moduledoc """
  An optional ExUnit formatter that says, at the end of a run, where the live tests' time went:

      # test/test_helper.exs
      ExUnit.start(
        exclude: [:telegram_e2e],
        formatters: [ExUnit.CLIFormatter, Telixir.Test.TimeProfile]
      )

  It prints, after ExUnit's own report:

      Time profile of 42 live tests: 180.4 s
        pacing                  129.9 s  72%  (212 sends)
        FLOOD_WAIT               12.0 s   7%  (2 waits)
        requests to Telegram     14.1 s   8%  (240 requests)
        the bot and the tests    24.4 s  14%

      The slowest, with their pacing and FLOOD_WAIT:
           9.8 s  (7.5 s + 0.0 s)  MyApp.E2E.TicketTest test a bug report gets a ticket
           6.1 s  (4.0 s + 0.0 s)  MyApp.E2E.OrderTest (module setup)

    * **pacing**: waiting for a turn to send (the `:pace` of `Telixir.Test.Case`)
    * **FLOOD_WAIT**: the waits Telegram asked for that the client slept through
    * **requests to Telegram**: the requests, without the waits above
    * **the bot and the tests**: the rest, mostly waiting for the bot's answers

  The time is the clock's: what overlaps is counted once, so the parts add up to the total. The
  total has the modules' setup (connecting, the `:ready` check) and the tests' teardown.

  It's in color when ExUnit's report is: in a terminal, unless ExUnit's `:colors` option says
  otherwise. Files and CI logs get plain text.

  Only the tests tagged `:telegram_e2e` count, which `Telixir.Test.Case` does for live ones.
  A run without any prints nothing. It works from the events of `Telixir.Test.Telemetry` and
  `Telixir.Telemetry`: attach to those for a report of your own.
  """

  use GenServer

  alias Telixir.Test.TimeProfile.Report

  @pace [:telixir_test, :pace, :stop]
  @retry [:telixir, :request, :retry]
  @requests [[:telixir, :request, :stop], [:telixir, :request, :exception]]

  @impl GenServer
  def init(opts) do
    # The setting of ExUnit's own formatter (`mix test --color`, `colors: [enabled: false]`).
    color? = Keyword.get_lazy(opts[:colors] || [], :enabled, &IO.ANSI.enabled?/0)
    handler = {__MODULE__, self()}
    events = [@pace, @retry | @requests]
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.handle_event/4, self())
    state = %{handler: handler, color?: color?, module: nil, test: nil}
    {:ok, Map.merge(state, %{spans: [], modules: [], tests: []})}
  end

  @doc false
  @spec handle_event([atom()], map(), map(), pid()) :: :ok
  def handle_event(@pace, %{duration: duration}, _meta, pid), do: ended(pid, :pace, duration)

  # Emitted before the client sleeps.
  def handle_event(@retry, %{wait: wait}, %{reason: :flood_wait}, pid) do
    now = System.monotonic_time()
    until = now + System.convert_time_unit(wait, :millisecond, :native)
    GenServer.cast(pid, {:span, {:flood, now, until}})
  end

  def handle_event(@retry, _measurements, _meta, _pid), do: :ok
  def handle_event(_request, %{duration: time}, _meta, pid), do: ended(pid, :request, time)

  defp ended(pid, kind, duration) do
    now = System.monotonic_time()
    GenServer.cast(pid, {:span, {kind, now - duration, now}})
  end

  @impl GenServer
  def handle_cast({:span, span}, state), do: {:noreply, %{state | spans: [span | state.spans]}}

  # Live modules aren't async, so they run one at a time, after the async ones: the module and
  # the test that are open are the live ones.
  def handle_cast({:module_started, %{name: name, tests: tests}}, state) do
    module = if Enum.any?(tests, &live?/1), do: {name, System.monotonic_time(), false}
    {:noreply, if(module, do: %{state | module: module}, else: state)}
  end

  def handle_cast({:test_started, test}, %{module: {_name, _from, _ran?}} = state) do
    if live?(test) and runs?(test.state),
      do: {:noreply, start_test(state, test, System.monotonic_time())},
      else: {:noreply, state}
  end

  def handle_cast({:test_finished, _test}, %{test: {_label, _from}} = state),
    do: {:noreply, finish_test(state, System.monotonic_time())}

  def handle_cast({:module_finished, %{name: name}}, %{module: {name, _from, _ran?}} = state),
    do: {:noreply, finish_module(state, System.monotonic_time())}

  def handle_cast(_event, state), do: {:noreply, state}

  # Printed here, not on :suite_finished: ExUnit stops the formatters one by one, and the one
  # listed before this has printed its report by then.
  # What's still open was cut short (max failures, Ctrl+\\).
  @impl GenServer
  def terminate(_reason, state) do
    :ok = :telemetry.detach(state.handler)
    now = System.monotonic_time()

    done =
      state
      |> finish_test(now)
      |> finish_module(now)

    print(done)
  end

  defp print(%{modules: []}), do: :ok

  defp print(state) do
    text = Report.text(state.modules, state.tests, state.spans, state.color?)
    # A formatter's report is its output, not a debugging leftover.
    # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
    IO.puts(text)
  end

  defp live?(%{tags: tags}), do: Map.get(tags, :telegram_e2e, false) != false

  # A test whose setup_all failed is reported too: its module's time was spent.
  defp runs?({reason, _why}) when reason in [:excluded, :skipped], do: false
  defp runs?(_state), do: true

  # The module's first test ends its setup.
  defp start_test(%{module: {name, from, false}} = state, test, now) do
    setup = {:setup, "#{inspect(name)} (module setup)", from, now}
    start_test(%{state | module: {name, from, true}, tests: [setup | state.tests]}, test, now)
  end

  defp start_test(%{module: {name, _from, true}} = state, test, now),
    do: %{state | test: {"#{inspect(name)} #{test.name}", now}}

  defp finish_test(%{test: nil} = state, _now), do: state

  defp finish_test(%{test: {label, from}} = state, now),
    do: %{state | test: nil, tests: [{:test, label, from, now} | state.tests]}

  defp finish_module(%{module: {_name, from, true}} = state, now),
    do: %{state | module: nil, modules: [{from, now} | state.modules]}

  defp finish_module(state, _now), do: %{state | module: nil}
end
