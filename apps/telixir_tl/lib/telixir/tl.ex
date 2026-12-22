defmodule Telixir.TL do
  @moduledoc """
  Telegram Type Language (TL): schema parsing, compile-time code generation, and binary
  encoding/decoding of TL objects.
  """

  @doc """
  Whether flag `name` is set on a decoded `object`, whatever its shape.

  Most objects carry each flag-only (`true`) field as its own key (`%{silent: true}`). The few
  constructors that would pass 32 keys (`message`, `user`, `channel`, `userFull`,
  `channelFull`, `config`, `starsTransaction`) carry the set ones as a list under `:flags`
  instead, which keeps their maps fast to build (see `Telixir.TL.Api`).

  ## Examples

      iex> Telixir.TL.flag?(%{_: :user, id: 7, flags: [:contact, :bot]}, :bot)
      true
      iex> Telixir.TL.flag?(%{_: :user, id: 7, flags: []}, :bot)
      false
      iex> Telixir.TL.flag?(%{_: :messageMediaPhoto, spoiler: true}, :spoiler)
      true

  """
  @spec flag?(map(), atom()) :: boolean()
  def flag?(%{flags: flags}, name) when is_list(flags), do: :lists.member(name, flags)
  def flag?(%{} = object, name), do: Map.get(object, name) == true
end
