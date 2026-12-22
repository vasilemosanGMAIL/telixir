defmodule Telixir.Client.InviteLinks do
  @moduledoc """
  Invite links to groups and channels, in the caller's process: `Telixir.create_invite_link/3`
  (`messages.exportChatInvite`).
  """

  alias Telixir.Client.Requests
  alias Telixir.Client.Resolver

  @default_timeout 30_000

  @doc "See `Telixir.create_invite_link/3`."
  @spec create(term(), Telixir.Peer.t(), keyword()) ::
          {:ok, Telixir.Invite.t()} | {:error, Telixir.Error.t()}
  def create(client, peer, opts) do
    opts =
      Keyword.validate!(opts,
        expires: nil,
        usage_limit: nil,
        request_needed: false,
        title: nil,
        timeout: @default_timeout
      )

    fields = link_fields!(opts)
    deadline = Requests.deadline(opts[:timeout])

    with {:ok, {input, _id}} <- Resolver.resolve(client, peer, Requests.left(deadline)),
         request = Map.merge(fields, %{_: :"messages.exportChatInvite", peer: input}),
         {:ok, invite} <- Requests.invoke(client, request, timeout: Requests.left(deadline)) do
      {:ok, Telixir.Invite.from_tl(invite)}
    end
  end

  # Values are shown: none of these options holds a secret.
  defp link_fields!(opts) do
    request_needed = opts[:request_needed]
    usage_limit = opts[:usage_limit]

    unless is_boolean(request_needed),
      do:
        raise(ArgumentError, "request_needed: expects a boolean, got: #{inspect(request_needed)}")

    unless is_nil(usage_limit) or (is_integer(usage_limit) and usage_limit in 1..99_999),
      do: raise(ArgumentError, "usage_limit: expects 1 to 99999, got: #{inspect(usage_limit)}")

    # Telegram refuses both: a link that asks an admin has no limit to count against.
    if request_needed and usage_limit,
      do: raise(ArgumentError, "usage_limit: can't go with request_needed: true")

    %{
      expire_date: expires!(opts[:expires]),
      usage_limit: usage_limit,
      request_needed: request_needed,
      title: title!(opts[:title])
    }
  end

  defp expires!(nil), do: nil
  defp expires!(%DateTime{} = at), do: DateTime.to_unix(at)

  defp expires!(other),
    do: raise(ArgumentError, "expires: expects a DateTime, got: #{inspect(other)}")

  defp title!(nil), do: nil
  defp title!(title) when is_binary(title), do: title
  defp title!(other), do: raise(ArgumentError, "title: expects a string, got: #{inspect(other)}")
end
