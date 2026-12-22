defmodule Telixir.TL.Check do
  @moduledoc """
  Checks an object or function call against its schema before it's encoded, and says what's
  wrong: an unknown name, a missing required field, a field the combinator doesn't have (with
  the closest known one), or something that isn't a TL object where one belongs. Nested objects
  and vectors are checked too.

  The encoder itself only checks what it must (it reads the fields it knows): a misspelled
  optional field is silently left out there. This is for requests written by hand
  (`Telixir.invoke/3`), not for the library's own, which don't pay for it.
  """

  @doc """
  `:ok`, or `{:error, message}` saying what's wrong with `object` for `schema` (`Telixir.TL.Api`,
  `Telixir.TL.MTProto`, ...).

  ## Examples

      iex> Telixir.TL.Check.check(Telixir.TL.Api, %{_: :"help.getNearestDc"})
      :ok
      iex> Telixir.TL.Check.check(Telixir.TL.Api, %{_: :"messages.getHistory", peer: %{_: :inputPeerSelf}, limt: 10})
      {:error, "messages.getHistory has no field :limt (did you mean :limit?)"}
      iex> Telixir.TL.Check.check(Telixir.TL.Api, %{_: :"contacts.resolveUsername"})
      {:error, "contacts.resolveUsername needs :username"}

  """
  @spec check(module(), term()) :: :ok | {:error, String.t()}
  def check(schema, %{_: name} = object) when is_atom(name) do
    case schema.__fields__(name) do
      :error -> {:error, "#{name} isn't in the schema (layer #{layer(schema)})"}
      fields -> check_fields(schema, name, object, fields)
    end
  end

  def check(_schema, %{_: _name}),
    do: {:error, "a TL object's name under :_ is an atom, such as :\"help.getConfig\""}

  def check(_schema, %{__struct__: struct}),
    do: {:error, "#{inspect(struct)} isn't a TL object (for a peer: Telixir.input_peer/3)"}

  def check(_schema, %{} = map),
    do: {:error, "#{inspect(Map.keys(map))} isn't a TL object: a map needs its name under :_"}

  def check(schema, list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case check(schema, item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def check(_schema, _primitive), do: :ok

  # An unknown field first: a misspelled one (limt:) also makes its real one (limit:) missing.
  defp check_fields(schema, name, object, {required, optional, objects}) do
    given = for {key, value} <- object, key != :_, value != nil, do: key

    with :ok <- known(name, given, required ++ optional),
         :ok <- complete(name, required -- given),
         :ok <- shapes(name, object, objects) do
      values = for {key, value} <- object, key != :_, do: value
      check(schema, values)
    end
  end

  defp known(name, given, known) do
    case given -- known do
      [] -> :ok
      unknown -> {:error, "#{name} has no field #{unknown_field(unknown, known)}"}
    end
  end

  defp complete(_name, []), do: :ok
  defp complete(name, missing), do: {:error, "#{name} needs #{listed(missing)}"}

  # A field that takes a TL object must get a map (or a list of maps): anything else would
  # reach the encoder, whose error shows the value, a password say. Only the field is named.
  defp shapes(name, object, objects) do
    Enum.find_value(objects, :ok, fn {field, kind} ->
      shape(name, field, kind, Map.get(object, field))
    end)
  end

  defp shape(_name, _field, _kind, nil), do: nil
  defp shape(_name, _field, :one, %{}), do: nil

  defp shape(name, field, :many, list) when is_list(list) do
    if Enum.all?(list, &is_map/1),
      do: nil,
      else: {:error, "#{name} #{inspect(field)} needs a list of TL objects"}
  end

  defp shape(name, :peer, :one, _value),
    do: {:error, "#{name} :peer needs a TL object, an InputPeer (Telixir.input_peer/3)"}

  defp shape(name, field, :one, _value),
    do: {:error, "#{name} #{inspect(field)} needs a TL object (a map with its name under :_)"}

  defp shape(name, field, :many, _value),
    do: {:error, "#{name} #{inspect(field)} needs a list of TL objects"}

  defp listed(keys), do: Enum.map_join(keys, ", ", &inspect/1)

  defp unknown_field([key | _more], []), do: inspect(key)

  defp unknown_field([key | _more], known) do
    name = to_string(key)
    closest = Enum.max_by(known, &similarity(name, &1))
    score = similarity(name, closest)
    if score >= 0.8, do: "#{inspect(key)} (did you mean #{inspect(closest)}?)", else: inspect(key)
  end

  defp similarity(name, field) do
    other = Atom.to_string(field)
    String.jaro_distance(name, other)
  end

  defp layer(schema) do
    if function_exported?(schema, :layer, 0), do: schema.layer(), else: "n/a"
  end
end
