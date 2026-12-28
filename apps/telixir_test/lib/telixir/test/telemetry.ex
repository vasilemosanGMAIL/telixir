defmodule Telixir.Test.Telemetry do
  @moduledoc """
  The `:telemetry` events of the test helpers, to see where a live suite's time goes.

  The requests to Telegram and the `FLOOD_WAIT`s slept through have events of their own, in
  `Telixir.Telemetry`. Attach to both:

      :telemetry.attach_many(
        "suite-times",
        Telixir.Test.Telemetry.events() ++ Telixir.Telemetry.events(),
        &MyApp.SuiteTimes.handle_event/4,
        nil
      )

  ## Pacing

  `[:telixir_test, :pace, :stop]`: a helper is done waiting for its turn to send (the `:pace` of
  `Telixir.Test.Case`). There's one for every paced send, also when it didn't have to wait, and
  none with `pace: 0` or on a `Telixir.Test.Fake`, which has no pace. A test that's killed while it
  waits (ExUnit's `:timeout`) emits none for that wait.

    * Measurements: `:duration`, the time waited (native units: see
      `System.convert_time_unit/3`), close to 0 when it didn't have to wait.
    * Metadata: `:account`, the `Telixir.Test.Account` the send is for (or what
      `Telixir.Test.Chat.open/3` got: its `:account`, else its client); `:pace`, the least time
      between two sends that was asked for, in ms.

  The handler runs in the process that waited, usually the test's, so `self/0` there tells which
  test it was.
  """

  @typedoc "An event name."
  @type event :: [:telixir_test | :pace | :stop, ...]

  @events [[:telixir_test, :pace, :stop]]

  @doc """
  Every event the test helpers emit.

      iex> Telixir.Test.Telemetry.events()
      [[:telixir_test, :pace, :stop]]
  """
  @spec events() :: [event(), ...]
  def events, do: @events
end
