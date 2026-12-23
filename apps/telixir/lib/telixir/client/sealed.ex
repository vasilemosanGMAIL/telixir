defmodule Telixir.Client.Sealed do
  @moduledoc """
  Terms sealed with a 32-byte key, as `Telixir.Storage.File` and `Telixir.Session` keep sessions:
  AES-256-GCM, so a changed byte or a wrong key is `{:error, :decrypt_failed}`, never
  garbage. Bytes that decrypt but hold data this version can't read are
  `{:error, :invalid_data}`. Opening never raises, so a session's contents can't end up in a
  stack trace.
  """

  alias Telixir.MTProto.AuthKey
  alias Telixir.Storage.Data
  alias Telixir.Storage.Peer

  # A finite list keeps pre-0.2 sessions readable without loading old applications or
  # creating atoms from file contents. Authentication and safe term decoding stay unchanged.
  @legacy_modules %{
    :"Elixir.TG.Storage.Data" => Data,
    :"Elixir.TG.Storage.Peer" => Peer,
    :"Elixir.MTProto.AuthKey" => AuthKey
  }
  @legacy_names for module <- Map.keys(@legacy_modules), do: :erlang.atom_to_binary(module)

  @magic "TGS1"

  @doc "Seals `term` with `key`; `aad` names what it is (a session, peers)."
  @spec seal(term(), <<_::256>>, binary()) :: [binary(), ...]
  def seal(term, <<_bytes::256>> = key, aad) do
    iv = :crypto.strong_rand_bytes(12)
    plain = :erlang.term_to_binary(term)
    {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plain, aad, true)
    [@magic, iv, tag, cipher]
  end

  @doc "Opens what `seal/3` sealed with the same `key` and `aad`."
  @spec open(binary(), <<_::256>>, binary()) ::
          {:ok, term()} | {:error, :decrypt_failed | :invalid_data}
  def open(<<@magic, iv::binary-12, tag::binary-16, cipher::binary>>, key, aad) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, cipher, aad, tag, false) do
      :error -> {:error, :decrypt_failed}
      plain -> decode(plain)
    end
  end

  def open(_contents, _key, _aad), do: {:error, :decrypt_failed}

  # :safe refuses atoms the VM doesn't know yet. Where modules load on first use (mix, iex),
  # the saved data's struct and field names may not exist yet when it's read before the
  # client's code ran: loading the library's modules creates them, then it's decoded again.
  # A failure never raises: the exception would show the session's bytes (its auth key) in a
  # stack trace.
  defp decode(plain) do
    {:ok, safe_term(plain)}
  rescue
    ArgumentError -> decode_after_loading(plain)
  end

  defp decode_after_loading(plain) do
    _loaded = for app <- [:telixir_mtproto, :telixir], do: load_modules(app)
    {:ok, safe_term(plain)}
  rescue
    ArgumentError -> {:error, :invalid_data}
  end

  defp load_modules(app) do
    modules = Application.spec(app, :modules) || []
    Enum.each(modules, &Code.ensure_loaded/1)
  end

  # Only decrypted (so authenticated, written by us with the key) bytes reach binary_to_term,
  # and :safe refuses new atoms and functions.
  # sobelow_skip ["Misc.BinToTerm"]
  defp safe_term(plain) do
    term = :erlang.binary_to_term(plain, [:safe])
    if legacy?(plain), do: upgrade(term), else: term
  end

  # term_to_binary/1 writes atoms by name, so bytes without an old module's name hold no old
  # struct. Looking for the names costs a tenth of rebuilding every map, which took as long as
  # the decoding itself on each save of a large peer cache (bench/storage_peers.exs). A name
  # that's only text in the data costs that walk and changes nothing.
  defp legacy?(plain), do: Enum.any?(@legacy_names, &(:binary.match(plain, &1) != :nomatch))

  defp upgrade(%{__struct__: module} = value) when is_map_key(@legacy_modules, module) do
    value
    |> Map.put(:__struct__, Map.fetch!(@legacy_modules, module))
    |> upgrade_fields()
  end

  defp upgrade(value) when is_map(value), do: upgrade_fields(value)
  defp upgrade([head | tail]), do: [upgrade(head) | upgrade(tail)]
  defp upgrade([]), do: []

  defp upgrade(value) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.map(&upgrade/1)
    |> List.to_tuple()
  end

  defp upgrade(value), do: value

  defp upgrade_fields(value) do
    value
    |> Map.to_list()
    |> Map.new(fn {key, item} -> {key, upgrade(item)} end)
  end
end
