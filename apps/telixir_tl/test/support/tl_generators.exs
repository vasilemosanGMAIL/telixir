defmodule Telixir.TL.Generators do
  @moduledoc """
  StreamData generators for any combinator of a generated schema module, built from the parsed
  schema. Optional fields follow random flag words, so shared flag bits stay consistent.
  """

  import StreamData

  alias Telixir.TL.Schema
  alias Telixir.TL.Schema.Codegen
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  @max_depth 2

  @typedoc "Combinators by name and constructors by result type."
  @type index :: %{
          by_name: %{String.t() => Combinator.t()},
          by_type: %{String.t() => [Combinator.t()]}
        }

  @doc "Parses `file` and keeps the combinators `schema` generated."
  @spec index(module(), Path.t()) :: index()
  def index(schema, file) do
    names = MapSet.new(schema.__names__(), &Atom.to_string/1)

    combinators =
      file
      |> File.read!()
      |> Schema.parse!()
      |> Enum.filter(&MapSet.member?(names, &1.name))

    constructors = Enum.filter(combinators, &(&1.kind == :constructor))

    %{
      by_name: Map.new(combinators, &{&1.name, &1}),
      by_type: Enum.group_by(constructors, & &1.result)
    }
  end

  @doc "A generator of `combinator` objects."
  @spec object(Combinator.t(), index()) :: StreamData.t(map())
  def object(%Combinator{} = combinator, index), do: object(combinator, index, 0)

  defp object(combinator, index, depth) do
    masks =
      for %Param{type: :flags, name: name} <- combinator.params,
          into: %{},
          do: {name, integer(0..0xFFFFFFFF)}

    bind(fixed_map(masks), fn words ->
      combinator.params
      |> Enum.reject(&(&1.type == :flags))
      |> Map.new(&{String.to_existing_atom(&1.name), field(&1, words, index, depth)})
      |> Map.put(:_, name_constant(combinator))
      |> group_flags(combinator, words)
      |> fixed_map()
    end)
  end

  # Past 32 keys, a constructor keeps its `true` flags as one list under :flags, in schema
  # order (Telixir.TL.Schema.Codegen.grouped?/1).
  defp group_flags(fields, combinator, words) do
    if Codegen.grouped?(combinator) do
      trues = for %Param{type: true} = param <- combinator.params, do: param
      set = for %Param{flag: {word, bit}, name: name} <- trues, set?(words, word, bit), do: name

      fields
      |> Map.drop(Enum.map(trues, &String.to_existing_atom(&1.name)))
      |> Map.put(:flags, constant(Enum.map(set, &String.to_existing_atom/1)))
    else
      fields
    end
  end

  defp set?(words, word, bit) do
    words
    |> Map.fetch!(word)
    |> Bitwise.band(Bitwise.bsl(1, bit))
    |> Kernel.!=(0)
  end

  defp name_constant(%Combinator{name: name}) do
    name
    |> String.to_existing_atom()
    |> constant()
  end

  defp field(%Param{flag: nil, type: type}, _words, index, depth), do: value(type, index, depth)

  defp field(%Param{flag: {word, bit}, type: type}, words, index, depth) do
    mask = Bitwise.bsl(1, bit)
    word_value = Map.fetch!(words, word)
    set? = Bitwise.band(word_value, mask) != 0

    case {set?, type} do
      {set?, true} -> constant(set?)
      {false, _type} -> constant(nil)
      {true, type} -> value(type, index, depth)
    end
  end

  defp value(:int, _index, _depth), do: integer(-0x80000000..0x7FFFFFFF)
  defp value(:long, _index, _depth), do: integer(-0x8000000000000000..0x7FFFFFFFFFFFFFFF)
  defp value(:double, _index, _depth), do: float()
  defp value(:int128, _index, _depth), do: binary(length: 16)
  defp value(:int256, _index, _depth), do: binary(length: 32)
  defp value(:bool, _index, _depth), do: boolean()

  defp value(text, _index, _depth) when text in [:string, :bytes],
    do: one_of([binary(max_length: 8), binary(min_length: 254, max_length: 260)])

  defp value({:vector, _boxing, item}, index, depth),
    do: list_of(value(item, index, depth + 1), max_length: 2)

  defp value({:generic, _name}, _index, _depth), do: constant(%{_: :"help.getConfig"})
  defp value({:bare, name}, index, depth), do: bare(name, index, depth)
  defp value({:boxed, type}, index, depth), do: boxed(type, index, depth)

  defp bare(name, index, depth) do
    case Map.fetch(index.by_name, name) do
      {:ok, combinator} ->
        object(combinator, index, depth + 1)

      :error ->
        index.by_type
        |> Map.fetch!(name)
        |> single_object(index, depth)
    end
  end

  defp single_object([combinator], index, depth), do: object(combinator, index, depth + 1)

  defp boxed("Bool", _index, _depth), do: boolean()

  defp boxed(type, index, depth) do
    constructors = Map.fetch!(index.by_type, type)

    choices =
      if depth >= @max_depth,
        do: [Enum.min_by(constructors, &object_fields/1)],
        else: constructors

    choices
    |> Enum.map(&object(&1, index, depth + 1))
    |> one_of()
  end

  defp object_fields(%Combinator{params: params}),
    do: Enum.count(params, &(&1.flag == nil and match?({:boxed, _type}, &1.type)))
end
