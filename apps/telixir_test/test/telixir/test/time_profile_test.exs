defmodule Telixir.Test.TimeProfileTest do
  # The profile hears the events of every test that runs with it. A whole ExUnit run with it is
  # in Telixir.Test.LifecycleRunnerTest.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Telixir.Test.TimeProfile

  test "a live test's waits are in the report, and one cut short is too" do
    output =
      profile(fn pid ->
        test = %ExUnit.Test{name: :"test a", module: Live, tags: %{telegram_e2e: true}}
        GenServer.cast(pid, {:module_started, %ExUnit.TestModule{name: Live, tests: [test]}})
        GenServer.cast(pid, {:test_started, %{test | state: {:excluded, "tag"}}})
        GenServer.cast(pid, {:test_started, test})
        # Once it answers, the test has started for it; the spans below are after that.
        _state = :sys.get_state(pid)
        Process.sleep(20)
        time = System.convert_time_unit(5, :millisecond, :native)
        :telemetry.execute([:telixir_test, :pace, :stop], %{duration: time}, %{})
        :telemetry.execute([:telixir, :request, :stop], %{duration: time}, %{})
        :telemetry.execute([:telixir, :request, :retry], %{wait: 20}, %{reason: :flood_wait})
        :telemetry.execute([:telixir, :request, :retry], %{wait: 20}, %{reason: :migrate})
        Process.sleep(30)
      end)

    assert output =~ "\e[1mTime profile of 1 live test:"
    assert output =~ ~r/pacing .* \(1 send\)/
    assert output =~ ~r/requests to Telegram .* \(1 request\)/
    assert output =~ ~r/FLOOD_WAIT .* \(1 wait\)/
    assert output =~ "Live test a"
    assert output =~ "Live (module setup)"
  end

  test "a run without live tests prints nothing" do
    test = %ExUnit.Test{name: :"test a", module: Offline, tags: %{}}
    live = %{test | tags: %{telegram_e2e: true}, state: {:excluded, "tag"}}

    output =
      profile(fn pid ->
        for test <- [test, live] do
          module = %ExUnit.TestModule{name: Offline, tests: [test]}
          GenServer.cast(pid, {:module_started, module})
          GenServer.cast(pid, {:test_started, test})
          GenServer.cast(pid, {:test_finished, test})
          GenServer.cast(pid, {:module_finished, module})
        end

        GenServer.cast(pid, {:suite_finished, %{}})
      end)

    assert output == ""
    # Without the option, the terminal decides.
    assert {:ok, %{color?: color?, handler: handler}} = TimeProfile.init([])
    :ok = :telemetry.detach(handler)
    assert color? == IO.ANSI.enabled?()
  end

  defp profile(fun) do
    capture_io(fn ->
      {:ok, pid} = GenServer.start_link(TimeProfile, colors: [enabled: true])
      fun.(pid)
      :ok = GenServer.stop(pid)
    end)
  end
end
