defmodule Telixir.MTProto.Session.Pending do
  @moduledoc """
  Bounded request admission and lifetime tracking, including requests waiting for a connection.

  A monitor reference indexes each request's current message id (or queued position), so
  expiry and caller death remove it without scanning the pending map. Resends keep the same
  timer and deadline. Expiry stops future sends; it cannot undo an RPC already sent.

  A timer per request costs less than one timer for the earliest deadline would: that needs
  a sorted set of deadlines, whose add and delete take 0.62 us against 0.22 us for
  `send_after` and `cancel_timer` (`bench/small_items.exs`).
  """

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Session.Data

  @doc "Validates the configured request capacity before starting a session."
  @spec validate_limit(keyword()) :: :ok
  def validate_limit(opts) do
    limit = Keyword.get(opts, :max_pending, 1024)

    unless is_integer(limit) and limit > 0 do
      raise ArgumentError, ":max_pending must be a positive integer"
    end

    :ok
  end

  @doc """
  Checks the timing options of `Telixir.MTProto.Session.start_link/1` (raises `ArgumentError`):
  positive integers of ms, and `:keepalive` at most 70 s (the server closes a connection that
  sends no ping for 75 s).
  """
  @spec validate_timing(keyword()) :: :ok
  def validate_timing(opts) do
    for {name, value} <- Keyword.take(opts, [:handshake_timeout, :keepalive, :send_timeout]),
        not (is_integer(value) and value > 0) do
      raise ArgumentError, "#{inspect(name)} must be a positive integer (ms)"
    end

    if Keyword.get(opts, :keepalive, 0) > 70_000,
      do: raise(ArgumentError, ":keepalive must be at most 70 s: the server waits 75 s")

    :ok
  end

  @doc "The monotonic deadline for a call's timeout."
  @spec deadline(timeout()) :: integer() | :infinity
  def deadline(:infinity), do: :infinity

  def deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  @doc "Whether a call has exhausted its original timeout."
  @spec expired?(integer() | :infinity) :: boolean()
  def expired?(:infinity), do: false
  def expired?(deadline), do: deadline <= System.monotonic_time(:millisecond)

  @doc "Admits a caller, with an expiry timer and caller monitor."
  @spec admit(Data.t(), :gen_statem.from(), iodata(), :rpc | :ping, integer() | :infinity) ::
          {:ok, Data.t(), Data.request()} | {:error, Error.t()}
  def admit(data, from, body, kind, deadline) do
    cond do
      expired?(deadline) -> {:error, Error.new(:timeout)}
      map_size(data.callers) >= data.max_pending -> {:error, Error.new(:overloaded)}
      true -> monitor(data, from, body, kind, deadline)
    end
  end

  @doc "Pending message ids in send order."
  @spec pending_ids(Data.t()) :: [integer()]
  def pending_ids(data) do
    data.pending
    |> Map.keys()
    |> Enum.sort()
  end

  @doc "Queued requests in arrival order."
  @spec queued_requests(Data.t()) :: [{reference(), Data.request()}]
  def queued_requests(data),
    do: Enum.sort_by(data.queued, fn {_ref, request} -> request.order end)

  @doc "Queues an admitted request until connected."
  @spec queue(Data.t(), Data.request()) :: Data.t()
  def queue(data, request),
    do: %{data | queued: Map.put(data.queued, request.monitor, request)}

  @doc "Removes an expired request, or one whose caller died."
  @spec cancel(Data.t(), reference()) :: Data.t()
  def cancel(data, ref) do
    case Map.get(data.callers, ref) do
      nil ->
        data

      :queued ->
        {request, queued} = Map.pop(data.queued, ref)
        discard(%{data | queued: queued}, request)

      msg_id ->
        {request, pending} = Map.pop(data.pending, msg_id)
        discard(%{data | pending: pending}, request)
    end
  end

  @doc "Releases a request and reports expiry to its caller."
  @spec discard(Data.t(), Data.request()) :: Data.t()
  def discard(data, request) do
    :gen_statem.reply(request.from, {:error, Error.new(:timeout)})
    Data.release(data, request)
  end

  defp monitor(data, {pid, _tag} = from, body, kind, deadline) do
    ref = Process.monitor(pid)
    timer = expiry_timer(deadline, ref)

    request = %{
      from: from,
      body: body,
      kind: kind,
      deadline: deadline,
      monitor: ref,
      timer: timer,
      order: System.unique_integer([:monotonic]),
      container: nil,
      seq_no: nil
    }

    {:ok, %{data | callers: Map.put(data.callers, ref, :queued)}, request}
  end

  defp expiry_timer(:infinity, _ref), do: nil

  defp expiry_timer(deadline, ref) do
    delay = max(0, deadline - System.monotonic_time(:millisecond))
    Process.send_after(self(), {:request_expired, ref}, delay)
  end
end
