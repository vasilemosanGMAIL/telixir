defmodule Telixir.MTProto.PendingTest do
  use ExUnit.Case, async: true

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Outbox
  alias Telixir.MTProto.Session.Pending

  test "queued calls expire without waiting for connection and release capacity" do
    data = %Data{max_pending: 1}
    deadline = Pending.deadline(10)
    from = {self(), make_ref()}
    assert {:ok, admitted, request} = Pending.admit(data, from, "body", :rpc, deadline)
    queued = Pending.queue(admitted, request)

    assert {:error, %Error{reason: :overloaded}} =
             Pending.admit(queued, from, "second", :rpc, :infinity)

    assert_receive {:request_expired, ref}
    cleaned = Pending.cancel(queued, ref)
    assert cleaned.queued == %{}
    assert cleaned.callers == %{}
    assert Pending.cancel(cleaned, ref) == cleaned
    assert {:ok, _admitted, next} = Pending.admit(cleaned, from, "next", :rpc, :infinity)
    Data.release(cleaned, next)
  end

  test "calls already expired on arrival are never admitted" do
    assert {:error, %Error{reason: :timeout}} =
             Pending.admit(%Data{}, {self(), make_ref()}, "body", :rpc, Pending.deadline(0))
  end

  test "resend checks deadline even when its timer message has not been handled" do
    from = {self(), make_ref()}
    {:ok, data, request} = Pending.admit(%Data{}, from, "body", :rpc, :infinity)
    expired = %{request | deadline: Pending.deadline(0)}
    tracked = Data.track(data, 4, expired)
    assert {:keep_state, cleaned} = Outbox.resend(tracked, 4)
    assert cleaned.pending == %{}
    assert cleaned.callers == %{}
    assert cleaned.seq == 0
  end

  test "an expired queued call is not sent when connection becomes ready" do
    from = {self(), make_ref()}
    {:ok, data, request} = Pending.admit(%Data{}, from, "body", :rpc, :infinity)
    queued = Pending.queue(data, %{request | deadline: Pending.deadline(0)})
    assert {:keep_state, cleaned} = Outbox.resend_all(queued, [])
    assert cleaned.queued == %{}
    assert cleaned.callers == %{}
    assert cleaned.seq == 0
  end

  test "ack scheduling happens once and flushing permits a new deadline" do
    data = Data.ack_later(%Data{}, 1, 1)
    assert {scheduled, [{{:timeout, :ack}, 500, :flush}]} = Data.schedule_acks(data)

    assert {_next, []} =
             scheduled
             |> Data.ack_later(3, 1)
             |> Data.schedule_acks()

    assert {[1], empty} = Data.take_acks(scheduled)
    assert empty.ack_count == 0
    assert {^empty, []} = Data.schedule_acks(empty)

    assert {_next, [{{:timeout, :ack}, 500, :flush}]} =
             empty
             |> Data.ack_later(5, 1)
             |> Data.schedule_acks()
  end
end
