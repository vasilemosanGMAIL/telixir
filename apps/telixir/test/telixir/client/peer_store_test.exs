defmodule Telixir.Client.PeerStoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Telixir.Client.PeerStore

  defmodule Failing do
    @moduledoc false
    @spec load_peers(term()) :: {:error, term()}
    def load_peers(:timeout), do: {:error, :timeout}
    def load_peers(_state), do: {:error, %RuntimeError{message: "db is down"}}
    @spec put_peers(term(), list()) :: {:error, term()}
    def put_peers(_state, _peers), do: {:error, {:db, "secret row"}}

    @spec clear_peers(term()) :: {:error, term()}
    def clear_peers(_state), do: {:error, :closed}
  end

  test "a peer storage that fails is logged without data, and the client goes on" do
    log =
      capture_log(fn ->
        assert PeerStore.load({Failing, :timeout}) == []
        assert PeerStore.load({Failing, :other}) == []
        assert PeerStore.put({Failing, nil}, []) == :ok
        assert PeerStore.clear({Failing, nil}) == :ok
      end)

    assert log =~ "couldn't load the peer cache in storage (:timeout)"
    assert log =~ "(RuntimeError)"
    assert log =~ "couldn't save the peer cache in storage (an error)"
    assert log =~ "couldn't clear the peer cache in storage (:closed)"
    refute log =~ "secret row"
    refute log =~ "db is down"
  end
end
