defmodule Bench.LoadMetrics do
  @moduledoc "Bounded latency histograms and sampled process memory for local load runs."

  @doc "Creates a constant-size-until-buckets-fill accumulator."
  @spec new() :: map()
  def new, do: %{count: 0, success: 0, errors: %{}, all: %{}, successful: %{}}

  @doc "Adds a completed call without retaining a raw latency list."
  @spec record(map(), atom(), non_neg_integer()) :: map()
  def record(stats, status, us) do
    next = %{stats | count: stats.count + 1, all: increment(stats.all, bucket(us))}

    if status == :ok do
      %{next | success: next.success + 1, successful: increment(next.successful, bucket(us))}
    else
      %{next | errors: increment(next.errors, status)}
    end
  end

  @doc "Combines worker histograms."
  @spec merge(map(), map()) :: map()
  def merge(a, b) do
    %{
      count: a.count + b.count,
      success: a.success + b.success,
      errors: merge_counts(a.errors, b.errors),
      all: merge_counts(a.all, b.all),
      successful: merge_counts(a.successful, b.successful)
    }
  end

  @doc "Returns an upper-bound nearest-rank percentile, in microseconds."
  @spec percentile(map(), number()) :: non_neg_integer() | nil
  def percentile(histogram, fraction) do
    total = Enum.sum(Map.values(histogram))

    if total > 0 do
      rank = ceil(total * fraction)

      histogram
      |> Enum.sort()
      |> Enum.reduce_while(0, fn {value, count}, seen ->
        if seen + count >= rank, do: {:halt, value}, else: {:cont, seen + count}
      end)
    end
  end

  @doc "Formats counts, throughput and latency summaries."
  @spec summarize(map(), number()) :: map()
  def summarize(stats, seconds) do
    %{
      completed: stats.count,
      succeeded: stats.success,
      errors: stats.errors,
      completed_per_second: stats.count / seconds,
      successful_per_second: stats.success / seconds,
      all_latency_ms: quantiles(stats.all),
      successful_latency_ms: quantiles(stats.successful)
    }
  end

  @doc "Samples memory without copying session state or request bodies."
  @spec memory([pid()], [pid()]) :: map()
  def memory(client_pids, sessions) do
    vm = :erlang.memory()

    %{
      client_process_bytes: sum_info(client_pids, :memory),
      session_process_bytes: sum_info(sessions, :memory),
      session_mailbox_messages: sum_info(sessions, :message_queue_len),
      vm_total_bytes: vm[:total],
      vm_binary_bytes: vm[:binary]
    }
  end

  @doc "Starts a sampler retaining only maxima, not a growing sample list."
  @spec start_sampler([pid()], [pid()], pos_integer()) :: pid()
  def start_sampler(pids, sessions, interval) do
    spawn_link(fn -> sample_loop(pids, sessions, interval, %{}, 0) end)
  end

  @doc "Stops the sampler and returns its high-water observations."
  @spec stop_sampler(pid()) :: map()
  def stop_sampler(pid) do
    ref = make_ref()
    send(pid, {:stop, self(), ref})

    receive do
      {^ref, result} -> result
    after
      5000 -> raise "memory sampler did not stop"
    end
  end

  defp sample_loop(pids, sessions, interval, peak, count) do
    current = memory(pids, sessions)
    next = Map.merge(peak, current, fn _key, a, b -> max(a, b) end)

    receive do
      {:stop, from, ref} -> send(from, {ref, %{sample_count: count + 1, peak: next}})
    after
      interval -> sample_loop(pids, sessions, interval, next, count + 1)
    end
  end

  defp quantiles(histogram) do
    Map.new([p50: 0.50, p95: 0.95, p99: 0.99, max: 1.0], fn {name, fraction} ->
      value = percentile(histogram, fraction)
      {name, if(value, do: value / 1000, else: nil)}
    end)
  end

  defp bucket(us) do
    step =
      cond do
        us < 100 -> 1
        us < 1000 -> 10
        us < 10_000 -> 100
        us < 100_000 -> 1000
        us < 1_000_000 -> 10_000
        true -> 100_000
      end

    div(us + step - 1, step) * step
  end

  defp increment(map, key), do: Map.update(map, key, 1, &(&1 + 1))
  defp merge_counts(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  defp sum_info(pids, key) do
    Enum.reduce(pids, 0, fn pid, sum ->
      case Process.info(pid, key) do
        {^key, value} -> sum + value
        nil -> sum
      end
    end)
  end
end
