defmodule Telixir.MTProto.Session.Recovery do
  @moduledoc """
  Recovers messages that one side sent and the other didn't get, without running a request
  twice: requests the server asks for again keep their message ids (`repeat/2`), and answers
  the server announced are asked for (`ask/1`).
  Every function returns a `:gen_statem` callback result.
  """

  alias Telixir.MTProto.Service
  alias Telixir.MTProto.Session.Answers
  alias Telixir.MTProto.Session.Data
  alias Telixir.MTProto.Session.Outbox

  # Bodies repeated for one msg_resend_req, at most (or one body, if it's larger).
  @repeat_bytes 1_048_576

  @doc """
  Sends pending requests again as they were, with the same message ids and `seq_no`, in
  containers: the server asked for them (`msg_resend_req`). At most 1 MiB of bodies at a time;
  the server asks again for what's missing.
  """
  @spec repeat(Data.t(), [integer()]) :: Outbox.result()
  def repeat(data, msg_ids) do
    msg_ids
    |> Enum.sort()
    |> Enum.map(&numbered(data, &1))
    |> capped()
    |> Outbox.batches()
    |> Enum.reduce_while({:keep_state, data}, &repeat_batch/2)
  end

  defp capped([first | rest]) do
    {kept, _bytes} =
      Enum.reduce_while(rest, {[first], :erlang.iolist_size(first.body)}, fn request, acc ->
        {kept, bytes} = acc
        total = bytes + :erlang.iolist_size(request.body)
        if total > @repeat_bytes, do: {:halt, acc}, else: {:cont, {[request | kept], total}}
      end)

    :lists.reverse(kept)
  end

  defp repeat_batch(batch, {:keep_state, data}) do
    inner =
      for %{msg_id: msg_id, seq_no: seq_no} = request <- batch,
          reduce: [],
          do: (acc -> [{msg_id, seq_no, Map.delete(request, :msg_id)} | acc])

    case Outbox.send_container(data, inner) do
      {:keep_state, next} -> {:cont, {:keep_state, next}}
      disconnected -> {:halt, disconnected}
    end
  end

  defp numbered(data, msg_id) do
    request = Map.fetch!(data.pending, msg_id)
    Map.put(request, :msg_id, msg_id)
  end

  @doc """
  Asks the server for the answers it announced that haven't come, and schedules the next look
  (`Telixir.MTProto.Session.Answers`).
  """
  @spec ask(Data.t()) :: Outbox.result()
  def ask(data) do
    now = System.monotonic_time(:millisecond)
    {msg_ids, left, wait} = Answers.due(data.wanted, data.pending, now)
    timers = if wait, do: [{{:timeout, :answers}, wait, :ask}], else: []

    case ask_for(%{data | wanted: left}, msg_ids) do
      {:keep_state, next} -> {:keep_state, next, timers}
      disconnected -> disconnected
    end
  end

  defp ask_for(data, []), do: {:keep_state, data}

  defp ask_for(data, msg_ids),
    do: Outbox.send_service(data, Service.resend_request(msg_ids), true)
end
