defmodule Telixir.Test.LifecycleRunnerTest do
  # The child VM runs intentional failures and owns a separate fake account/session.
  use ExUnit.Case, async: true

  @tag timeout: 60_000
  test "ExUnit reports hook errors after a failed test, cleans up, and shares pacing" do
    executable = System.find_executable("mix")
    app = Path.expand("../../..", __DIR__)
    script = "test/support/lifecycle_scenario.exs"

    {output, status} =
      System.cmd(executable, ["run", script],
        cd: app,
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "intentional body failure"
    assert output =~ "standalone teardown failure"
    assert output =~ "LIFECYCLE_SCENARIO_OK"
  end
end
