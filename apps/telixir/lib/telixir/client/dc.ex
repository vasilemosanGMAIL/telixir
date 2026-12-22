defmodule Telixir.Client.DC do
  @moduledoc """
  DC addresses: the first one to connect to, and the others from `help.getConfig`.
  """

  @typedoc "A DC id with its address."
  @type address :: {pos_integer(), :inet.ip_address(), :inet.port_number()}

  # DC 2 is where the official apps start too; the server redirects (PHONE_MIGRATE_X, ...) when
  # an account lives elsewhere.
  @production {2, {149, 154, 167, 50}, 443}
  @test {2, {149, 154, 167, 40}, 443}

  # Each DC's IPv4 address, from TDLib's defaults (get_default_dc_options in
  # td/telegram/net/ConnectionCreator.cpp, at the commit in apps/telixir_tl/schema/README.md):
  # a first address only, the client learns the others from help.getConfig.
  @production_dcs %{
    1 => {149, 154, 175, 50},
    2 => {149, 154, 167, 51},
    3 => {149, 154, 175, 100},
    4 => {149, 154, 167, 91},
    5 => {149, 154, 171, 5}
  }
  @test_dcs %{1 => {149, 154, 175, 10}, 2 => {149, 154, 167, 40}, 3 => {149, 154, 175, 117}}

  @doc """
  The DC to connect to first.

  ## Examples

      iex> Telixir.Client.DC.bootstrap(true)
      {2, {149, 154, 167, 40}, 443}

  """
  @spec bootstrap(boolean()) :: address()
  def bootstrap(true), do: @test
  def bootstrap(false), do: @production

  @doc """
  The address of `dc_id` without a `help.getConfig` yet: for a session that names only its DC
  (an imported Pyrogram one). `:error` for a DC that isn't listed.

  ## Examples

      iex> Telixir.Client.DC.known(4, false)
      {:ok, {{149, 154, 167, 91}, 443}}
      iex> Telixir.Client.DC.known(4, true)
      :error

  """
  @spec known(pos_integer(), boolean()) :: {:ok, {:inet.ip_address(), 443}} | :error
  def known(dc_id, test?) do
    table = if test?, do: @test_dcs, else: @production_dcs

    case Map.fetch(table, dc_id) do
      {:ok, ip} -> {:ok, {ip, 443}}
      :error -> :error
    end
  end

  @doc """
  Every address of `dc_id` in a TL `config`, IPv4 ones first unless it says `force_try_ipv6`:
  what a session tries in turn when connecting fails. Media-only and CDN entries are left out, and so are those that only
  take obfuscated connections (`tcpo_only`) unless `obfuscated?`.

  ## Examples

      iex> option = &Telixir.TL.Defaults.object(:dcOption, [id: 1, port: 443] ++ &1)
      iex> options = [
      ...>   option.(ip_address: "2001:db8::a", ipv6: true),
      ...>   option.(ip_address: "10.0.0.1"),
      ...>   option.(ip_address: "10.0.0.2", tcpo_only: true),
      ...>   option.(ip_address: "10.0.0.3", media_only: true)
      ...> ]
      iex> config = %{dc_options: options}
      iex> Telixir.Client.DC.addresses(config, 1, false)
      [{{10, 0, 0, 1}, 443}, {{8193, 3512, 0, 0, 0, 0, 0, 10}, 443}]
      iex> Telixir.Client.DC.addresses(config, 1, true)
      [{{10, 0, 0, 1}, 443}, {{10, 0, 0, 2}, 443}, {{8193, 3512, 0, 0, 0, 0, 0, 10}, 443}]
      iex> Telixir.Client.DC.addresses(Map.put(config, :flags, [:force_try_ipv6]), 1, false)
      [{{8193, 3512, 0, 0, 0, 0, 0, 10}, 443}, {{10, 0, 0, 1}, 443}]

  """
  @spec addresses(map() | nil, pos_integer(), boolean()) ::
          [{:inet.ip_address(), :inet.port_number()}]
  def addresses(%{dc_options: options} = config, dc_id, obfuscated?) do
    options
    |> Enum.filter(&usable?(&1, dc_id, obfuscated?))
    |> in_order(config)
  end

  def addresses(_config, _dc_id, _obfuscated?), do: []

  @doc """
  Every address of CDN DC `dc_id` in a TL `config`, in the order of `addresses/3`: only
  the entries marked `cdn`, where `upload.fileCdnRedirect` sends a download.

  ## Examples

      iex> option = &Telixir.TL.Defaults.object(:dcOption, [id: 203, port: 443] ++ &1)
      iex> config = %{dc_options: [option.(ip_address: "10.0.0.9", cdn: true), option.(ip_address: "10.0.0.1")]}
      iex> Telixir.Client.DC.cdn_addresses(config, 203, false)
      [{{10, 0, 0, 9}, 443}]

  """
  @spec cdn_addresses(map() | nil, pos_integer(), boolean()) ::
          [{:inet.ip_address(), :inet.port_number()}]
  def cdn_addresses(%{dc_options: options} = config, dc_id, obfuscated?) do
    options
    |> Enum.filter(&cdn?(&1, dc_id, obfuscated?))
    |> in_order(config)
  end

  def cdn_addresses(_config, _dc_id, _obfuscated?), do: []

  @doc """
  Whether a TL `config` asks for IPv6 even where IPv4 works (`force_try_ipv6`).
  """
  @spec ipv6_first?(map() | nil) :: boolean()
  def ipv6_first?(%{flags: flags}), do: :force_try_ipv6 in flags
  def ipv6_first?(_config), do: false

  defp in_order(options, config) do
    {ipv6, ipv4} = Enum.split_with(options, & &1.ipv6)
    ordered = if ipv6_first?(config), do: ipv6 ++ ipv4, else: ipv4 ++ ipv6
    Enum.flat_map(ordered, &parse/1)
  end

  defp usable?(option, dc_id, obfuscated?) do
    option.id == dc_id and not option.media_only and not option.cdn and
      (obfuscated? or not option.tcpo_only)
  end

  defp cdn?(option, dc_id, obfuscated?) do
    option.id == dc_id and option.cdn and (obfuscated? or not option.tcpo_only)
  end

  # A port out of range would be refused by Telixir.MTProto.Session: such an entry is skipped.
  defp parse(%{port: port}) when port not in 1..65_535, do: []

  defp parse(%{ip_address: ip, port: port}) do
    charlist = String.to_charlist(ip)

    case :inet.parse_strict_address(charlist) do
      {:ok, address} -> [{address, port}]
      {:error, _reason} -> []
    end
  end
end
