defmodule Telixir.MTProto.Redact do
  @moduledoc """
  Keeps secrets and personal data (request bodies with phone numbers, message text, a
  handler's own state) out of the crash reports and `:sys.get_status/1` of processes that
  hold them: `Telixir.MTProto.Session` here, and the client's processes in `telixir`. Two parts,
  because OTP builds a crash report in two steps:

    * `format_status/1` - OTP passes it the state, the last message and the reason, but not
      the stack trace
    * `reraise/3` - OTP adds the stack trace afterwards, as raised. Elixir then prints the
      arguments of its top frame for a `FunctionClauseError` or a failed BIF (`Map.fetch!/2`
      fails in `:erlang.map_get/2`, with the whole map). So each callback catches what it
      raises and raises it again with every frame's arguments replaced by their count.
      `init/1` uses `reraise_redacted/3`: a start error goes to the caller and the supervisor
      with no `format_status/1` in between

  What stays, for debugging: the state's keys (or its name, for a state machine), message
  tags (`{:telixir_mtproto, :redacted}`), plain atom reasons, exception names, Erlang error tags
  (`{:badmatch, :redacted}`), and every frame's module, function, arity and location. An
  exception's fields (a `MatchError`'s term, say) can hold the very data this hides, so they
  go.
  """

  # This module's reraise/3 takes a kind, not an exception.
  import Kernel, except: [reraise: 3]

  @doc """
  Redacts an OTP status map (its `:state`, `:message`, `:reason` and `:log`). Never raises:
  should anything go wrong, everything is redacted (a crash here would make OTP print the
  status as it is).

  ## Examples

      iex> status = %{state: %{text: "hi"}, message: {:telixir_update, :bot, %{message: "hi"}}}
      iex> Telixir.MTProto.Redact.format_status(status)
      %{state: {:redacted, [:text]}, message: {:telixir_update, :redacted}}

      iex> Telixir.MTProto.Redact.format_status(%{state: :connected, reason: %KeyError{key: :key}})
      %{state: :connected, reason: KeyError}

  """
  @spec format_status(map()) :: map()
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &shape/1)
    |> Map.replace_lazy(:message, &tag/1)
    |> Map.replace_lazy(:reason, &reason/1)
    |> Map.replace(:log, [])
  rescue
    _error -> redact_all(status)
  end

  @doc """
  Raises `reason` (of `kind`) again with the arguments in `stack` replaced by their count. For a
  callback's `catch kind, reason -> Telixir.MTProto.Redact.reraise(kind, reason, __STACKTRACE__)`:
  OTP handles what it raises as before (a thrown reply stays a reply).

  ## Examples

      iex> stack = [{Map, :fetch!, [%{text: "hi"}, :key], [line: 1]}]
      iex> try do
      ...>   Telixir.MTProto.Redact.reraise(:error, :function_clause, stack)
      ...> catch
      ...>   :error, :function_clause -> __STACKTRACE__
      ...> end
      [{Map, :fetch!, 2, [line: 1]}]

  """
  @spec reraise(:error | :exit | :throw, term(), Exception.stacktrace()) :: no_return()
  # strip/1 keeps only frames :erlang.raise/3 accepts: given one it doesn't, it would return
  # :badarg instead of raising, and the error would be lost.
  def reraise(kind, reason, stack), do: :erlang.raise(kind, reason, strip(stack))

  @doc """
  Like `reraise/3`, with the reason redacted as `format_status/1` would (an exception becomes
  its name): for `init/1`, whose errors reach the starter and the supervisor directly.

  ## Examples

      iex> try do
      ...>   Telixir.MTProto.Redact.reraise_redacted(:error, {:badmatch, "secret"}, [])
      ...> catch
      ...>   :error, reason -> reason
      ...> end
      {:badmatch, :redacted}

  """
  @spec reraise_redacted(:error | :exit | :throw, term(), Exception.stacktrace()) :: no_return()
  def reraise_redacted(kind, reason, stack), do: reraise(kind, reason(reason), stack)

  defp redact_all(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  # A map's keys; an atom (a state machine's state name) as it is.
  defp shape(%{} = map), do: {:redacted, Map.keys(map)}
  defp shape(atom) when is_atom(atom), do: atom
  defp shape(_other), do: :redacted

  defp tag({:"$gen_call", _from, request}), do: {:"$gen_call", tag(request)}
  defp tag({:"$gen_cast", request}), do: {:"$gen_cast", tag(request)}
  defp tag(atom) when is_atom(atom), do: atom

  defp tag(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)),
    do: {elem(tuple, 0), :redacted}

  defp tag(_other), do: :redacted

  # OTP passes a raised exception on its own (the stack comes later); exits can carry one.
  defp reason(%{__exception__: true, __struct__: name}), do: name

  defp reason({%{__exception__: true, __struct__: name}, stack}) when is_list(stack),
    do: {name, strip(stack)}

  defp reason({other, stack}) when is_list(stack), do: {reason(other), strip(stack)}
  defp reason(atom) when is_atom(atom), do: atom
  defp reason({:shutdown, atom}) when is_atom(atom), do: {:shutdown, atom}
  # Erlang errors such as {:badmatch, term}: the tag says what failed, the term is data.
  defp reason(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)),
    do: {elem(tuple, 0), :redacted}

  defp reason(_other), do: :redacted

  # Frames that aren't valid are dropped (a stack trace with one would make :erlang.raise/3
  # refuse it), and a list that isn't proper ends the trace: nothing here raises.
  defp strip([frame | rest]) do
    case frame(frame) do
      nil -> strip(rest)
      stripped -> [stripped | strip(rest)]
    end
  end

  defp strip(_end_or_improper), do: []

  defp frame({module, fun, args, location})
       when is_atom(module) and is_atom(fun) and is_list(location),
       do: with_arity(args, &{module, fun, &1, location})

  defp frame({fun, args, location}) when is_function(fun) and is_list(location),
    do: with_arity(args, &{fun, &1, location})

  defp frame(_other), do: nil

  defp with_arity(arity, build) when is_integer(arity) and arity >= 0, do: build.(arity)

  defp with_arity(args, build) when is_list(args) do
    case count(args, 0) do
      nil -> nil
      arity -> build.(arity)
    end
  end

  defp with_arity(_other, _build), do: nil

  # length/1 raises on an improper list.
  defp count([_arg | rest], acc), do: count(rest, acc + 1)
  defp count([], acc), do: acc
  defp count(_improper, _acc), do: nil
end
