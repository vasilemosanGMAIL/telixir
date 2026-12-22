defmodule Telixir.Client.AlbumProgress do
  @moduledoc """
  One running total for an album's `:progress` callback: its files upload two at a time,
  each reporting its own bytes, and the caller wants the album's bytes sent so far against
  the album's size. Each file's count sits in an `:atomics` slot; a report sums them.
  """

  alias Telixir.Client.Upload

  @typedoc "The album's counts and the caller's callback (`nil` for none)."
  @type t ::
          {:atomics.atomics_ref(), pos_integer(), non_neg_integer(),
           (non_neg_integer(), non_neg_integer() -> term())}
          | nil

  @doc "The progress of an album of `files`, reported to `callback` (or nothing for `nil`)."
  @spec new([Upload.file()], (non_neg_integer(), non_neg_integer() -> term()) | nil) :: t()
  def new(_files, nil), do: nil

  def new(files, callback) when is_function(callback, 2) do
    total = Enum.reduce(files, 0, &(size(&1) + &2))
    count = length(files)
    {:atomics.new(count, signed: false), count, total, callback}
  end

  @doc "The `:progress` callback for the file at `index` (from 0), or `nil`."
  @spec for_file(t(), non_neg_integer()) :: (non_neg_integer(), non_neg_integer() -> term()) | nil
  def for_file(nil, _index), do: nil

  def for_file({counts, count, total, callback}, index) do
    fn sent, _file_size ->
      :ok = :atomics.put(counts, index + 1, sent)
      all = Enum.reduce(1..count, 0, &(:atomics.get(counts, &1) + &2))
      callback.(all, total)
    end
  end

  defp size(file) when is_struct(file), do: 0

  defp size(file) do
    case Upload.size(file) do
      {:ok, size} -> size
      {:error, _unreadable} -> 0
    end
  end
end
