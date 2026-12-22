defmodule Telixir.MTProto.RedactTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Redact

  doctest Telixir.MTProto.Redact

  test "format_status/1 never raises: a stack trace that isn't a list is dropped" do
    for reason <- [
          {:badarg, [1 | 2]},
          {%RuntimeError{message: "x"}, [1 | 2]},
          {{:a, [1 | 2]}, []}
        ] do
      assert %{reason: _redacted} = Redact.format_status(%{reason: reason})
    end
  end

  test "reraise/3 raises the same error, keeping only valid frames, never their arguments" do
    stack = [
      {Map, :fetch!, [%{text: "secret"}, :key], [file: ~c"lib/map.ex", line: 1]},
      :not_a_frame,
      {Map, :get, [:improper | :args], []},
      {Map, :put, 3, :not_a_location},
      {Map, :new, 0, []}
    ]

    {kind, reason, raised} =
      try do
        Redact.reraise(:error, :function_clause, stack)
      catch
        kind, reason -> {kind, reason, __STACKTRACE__}
      end

    assert {kind, reason} == {:error, :function_clause}
    assert raised == [{Map, :fetch!, 2, [file: ~c"lib/map.ex", line: 1]}, {Map, :new, 0, []}]
  end

  test "a thrown value and an exit keep their kind" do
    assert catch_throw(Redact.reraise(:throw, {:reply, :ok, %{}}, [])) == {:reply, :ok, %{}}
    assert catch_exit(Redact.reraise(:exit, :normal, [])) == :normal
  end

  test "a state machine keeps its state name" do
    assert Redact.format_status(%{state: :connected}) == %{state: :connected}
  end
end
