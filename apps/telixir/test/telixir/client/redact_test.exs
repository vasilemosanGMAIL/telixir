defmodule Telixir.Client.RedactTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  # Built like the client's processes: format_status/1, and callbacks that raise again
  # through Telixir.MTProto.Redact.reraise/3.
  alias Telixir.MTProto.FakeServer
  alias Telixir.MTProto.Redact

  defmodule Crashing do
    @moduledoc false
    use GenServer

    @impl GenServer
    def init(state) do
      start(state)
    catch
      kind, reason -> Redact.reraise_redacted(kind, reason, __STACKTRACE__)
    end

    @impl GenServer
    def terminate(reason, state) do
      stop(reason, state)
    catch
      kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
    end

    defp start(%{crash_at: :init} = state), do: {:ok, Map.fetch!(state, :missing)}
    defp start(state), do: {:ok, state}

    defp stop(_reason, %{crash_at: :terminate} = state), do: saved(state.text)
    defp stop(_reason, _state), do: :ok

    defp saved("never" <> _rest), do: :ok

    @impl GenServer
    def format_status(status), do: Redact.format_status(status)

    @impl GenServer
    def handle_cast(message, state) do
      cast(message, state)
    catch
      kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
    end

    @impl GenServer
    def handle_call(request, from, state) do
      call(request, from, state)
    catch
      kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
    end

    @impl GenServer
    def handle_info(message, state) do
      info(message, state)
    catch
      kind, reason -> Redact.reraise(kind, reason, __STACKTRACE__)
    end

    defp cast({:update, text}, %{text: other}) do
      # A MatchError carries the term it couldn't match: here, both texts.
      ^other = text
      {:noreply, %{text: text}}
    end

    defp call(:missing_key, _from, state), do: {:reply, Map.fetch!(state, :nope), state}
    defp call(:thrown_reply, _from, state), do: throw({:reply, :thrown, state})

    # No catch-all: an unexpected message is a FunctionClauseError, whose stack trace holds
    # the message and the state as arguments.
    defp info(:known, state), do: {:noreply, state}
  end

  @state %{text: "Hello from 99966 1 2345", phone: "+99966 1 2345"}

  for {name, crash} <- [
        {"a MatchError", :match},
        {"a message no clause matches", :no_clause},
        {"Map.fetch!/2 on the state", :missing_key}
      ] do
    test "a crash report shows no state, message or exception content: #{name}" do
      log =
        capture_log(fn ->
          {:ok, pid} = GenServer.start(Crashing, @state)
          ref = Process.monitor(pid)
          crash(pid, unquote(crash))
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
          # Let the logger write the report.
          Process.sleep(50)
        end)

      assert log =~ "terminating"
      assert log =~ "State: {:redacted, ["
      refute log =~ "99966"
      refute log =~ "Main St"
    end
  end

  defp crash(pid, :match), do: GenServer.cast(pid, {:update, "Private listing at Main St 1"})
  defp crash(pid, :no_clause), do: send(pid, {:update, "Main St 1, private"})
  defp crash(pid, :missing_key), do: catch_exit(GenServer.call(pid, :missing_key, 1_000))

  test "a crash in init/1 returns no state from start" do
    state = Map.put(@state, :crash_at, :init)
    log = capture_log(fn -> send(self(), GenServer.start(Crashing, state)) end)

    assert_received {:error, reason}
    refute inspect(reason, limit: :infinity) =~ "99966"
    refute log =~ "99966"
  end

  test "a crash in terminate/2 reports no state" do
    log =
      capture_log(fn ->
        {:ok, pid} = GenServer.start(Crashing, Map.put(@state, :crash_at, :terminate))
        ref = Process.monitor(pid)
        catch_exit(GenServer.stop(pid, :normal))
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
        Process.sleep(50)
      end)

    assert log =~ "terminating"
    refute log =~ "99966"
  end

  test "a thrown reply is still a reply" do
    {:ok, pid} = GenServer.start(Crashing, @state)
    assert GenServer.call(pid, :thrown_reply) == :thrown
  end

  test "the client's own processes report their state redacted" do
    fake = FakeTelegram.start()
    name = {:redact_test, make_ref()}

    {:ok, account} =
      Telixir.start_link(
        name: name,
        api_id: 1,
        api_hash: "test-hash",
        test: true,
        dc: {2, {127, 0, 0, 1}, fake.port},
        rsa_keys: [FakeServer.rsa().public]
      )

    for {module, pid, _type, _modules} <- Supervisor.which_children(account) do
      status = inspect(:sys.get_status(pid), limit: :infinity)
      assert status =~ "{:redacted, [", "#{inspect(module)} shows its state"
      refute status =~ "test-hash"
    end
  end
end
