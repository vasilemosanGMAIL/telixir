defmodule Telixir.Client.Profile do
  @moduledoc """
  The functions behind `Telixir.update_profile/2` and `Telixir.set_username/3`: they change the
  account and refresh `Telixir.me/2`'s cache with what Telegram returns. Run in the caller's
  process.
  """

  alias Telixir.Client.Client
  alias Telixir.Client.Requests

  @default_timeout 30_000

  # Telegram's rule: 5 to 32 characters, from a letter, not ending with _.
  @username ~r/\A[A-Za-z][A-Za-z0-9_]{3,30}[A-Za-z0-9]\z/
  @username_rule "5 to 32 of A-Z, a-z, 0-9 and _, starting with a letter"

  @doc "See `Telixir.update_profile/2`."
  @spec update(term(), keyword()) :: {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def update(client, opts) do
    opts = Keyword.validate!(opts, [:first_name, :last_name, :about, timeout: @default_timeout])
    fields = Keyword.take(opts, [:first_name, :last_name, :about])

    if fields == [],
      do: raise(ArgumentError, "Telixir.update_profile/2 needs :first_name, :last_name or :about")

    Enum.each(fields, &check_field!/1)

    request = Map.new([{:_, :"account.updateProfile"} | fields])
    user(client, request, opts[:timeout])
  end

  defp check_field!({:first_name, name}) when is_binary(name) and name != "", do: :ok
  defp check_field!({key, text}) when key in [:last_name, :about] and is_binary(text), do: :ok

  defp check_field!({key, value}) do
    raise ArgumentError,
          "Telixir.update_profile/2: #{key} must be a string#{nonempty(key)}, got: #{inspect(value)}"
  end

  defp nonempty(:first_name), do: " that isn't empty"
  defp nonempty(_key), do: ""

  @doc "See `Telixir.set_username/3`."
  @spec username(term(), String.t() | nil, keyword()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def username(client, name, opts) do
    opts = Keyword.validate!(opts, timeout: @default_timeout)
    request = %{_: :"account.updateUsername", username: checked_username!(name)}
    user(client, request, opts[:timeout])
  end

  defp checked_username!(nil), do: ""

  defp checked_username!(name) when is_binary(name) do
    if Regex.match?(@username, name),
      do: name,
      else: raise(ArgumentError, "not a Telegram username (#{@username_rule}): #{inspect(name)}")
  end

  defp checked_username!(other),
    do: raise(ArgumentError, "a username is a string or nil, got: #{inspect(other)}")

  defp user(client, request, timeout) do
    case Requests.invoke(client, request, timeout: timeout) do
      {:ok, %{_: :user} = raw} ->
        _users = Requests.remember(client, %{users: [raw], chats: []})
        me = Telixir.User.from_tl(raw)
        # Telixir.me/2's cache, best effort: a client that stopped meanwhile keeps nothing.
        _kept = Client.keep_me(client, me)
        {:ok, me}

      {:ok, _other} ->
        {:error, Telixir.Error.new(:protocol, "#{request._} returned no user")}

      {:error, _error} = error ->
        error
    end
  end
end
