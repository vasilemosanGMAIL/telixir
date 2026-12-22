defmodule Telixir.TL.Defaults do
  @moduledoc """
  Builds any `Telixir.TL.Api` object with neutral values (0, "", false, [], nil), so fake servers can
  answer with big objects such as `config` by naming only the fields a test cares about.
  """

  alias Telixir.TL.Api
  alias Telixir.TL.Schema
  alias Telixir.TL.Schema.Codegen
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  @schema Path.expand("../../../telixir_tl/schema/telegram_api.tl", __DIR__)

  @doc """
  A `name` object with every field filled, then `fields` merged over it. For the constructors
  that keep their `true` flags in a `:flags` list (`user`, `message`, `channel`, ...), a flag
  given as its own key (`bot: true`) goes into that list, in schema order.
  """
  @spec object(atom(), map() | keyword()) :: map()
  def object(name, fields \\ %{}) do
    combinator = Map.fetch!(index().by_name, Atom.to_string(name))

    combinator
    |> build()
    |> Map.merge(Map.new(fields))
    |> group(combinator)
  end

  defp build(%Combinator{name: name, params: params} = combinator) do
    params
    |> Enum.reject(&(&1.type == :flags))
    |> Map.new(&{String.to_existing_atom(&1.name), value(&1)})
    |> Map.put(:_, String.to_existing_atom(name))
    |> group(combinator)
  end

  defp group(object, combinator) do
    if Codegen.grouped?(combinator) do
      names =
        for %Param{type: true, name: name} <- combinator.params, do: String.to_existing_atom(name)

      given = Map.get(object, :flags, [])
      set = for name <- names, name in given or Map.get(object, name) == true, do: name

      object
      |> Map.drop(names)
      |> Map.put(:flags, set)
    else
      object
    end
  end

  defp value(%Param{flag: {_word, _bit}, type: true}), do: false
  defp value(%Param{flag: {_word, _bit}}), do: nil
  defp value(%Param{type: type}), do: neutral(type)

  defp neutral(type) when type in [:int, :long], do: 0
  defp neutral(:double), do: 0.0
  defp neutral(:int128), do: <<0::128>>
  defp neutral(:int256), do: <<0::256>>
  defp neutral(type) when type in [:string, :bytes], do: ""
  defp neutral(:bool), do: false
  defp neutral({:vector, _boxing, _item}), do: []
  defp neutral({:generic, _name}), do: %{_: :"help.getConfig"}
  defp neutral({:bare, name}), do: build(Map.fetch!(index().by_name, name))

  # The constructor with the fewest fields keeps nested defaults small and finite.
  defp neutral({:boxed, type}) do
    index().by_type
    |> Map.fetch!(type)
    |> Enum.min_by(&length(&1.params))
    |> build()
  end

  defp index do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> build_index()
      index -> index
    end
  end

  defp build_index do
    names = MapSet.new(Api.__names__(), &Atom.to_string/1)

    combinators =
      @schema
      |> File.read!()
      |> Schema.parse!()
      |> Enum.filter(&MapSet.member?(names, &1.name))

    constructors = Enum.filter(combinators, &(&1.kind == :constructor))

    index = %{
      by_name: Map.new(combinators, &{&1.name, &1}),
      by_type: Enum.group_by(constructors, & &1.result)
    }

    :persistent_term.put(__MODULE__, index)
    index
  end
end
