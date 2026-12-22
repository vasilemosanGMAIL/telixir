defmodule Telixir.Invite do
  @moduledoc """
  An invite link to a group or channel, from `Telixir.create_invite_link/3`, or the link someone
  joined by (`Telixir.MemberUpdate`).

    * `link` - the URL (`https://t.me/+...`), which `Telixir.join_chat/3` takes
    * `title` - its name in the chat's list of links, or `nil`
    * `creator_id` - the admin who made it
    * `expires_at` - a `DateTime`, or `nil` for never
    * `usage_limit` - how many may join by it, or `nil` for any number
    * `usage` - how many joined by it so far, when Telegram says
    * `request_needed?` - joining asks an admin first
    * `permanent?` - the chat's main link
    * `revoked?` - it no longer works
    * `raw` - the TL `chatInviteExported`; left out of `inspect/1`

  `inspect/1` leaves out `link`: anyone who has it can join the chat.
  """

  # The link is a key to the chat: anyone who has it can join. Read it from the field.
  @derive {Inspect, except: [:raw, :link]}
  @enforce_keys [:link]
  defstruct [
    :link,
    :title,
    :creator_id,
    :expires_at,
    :usage_limit,
    :usage,
    request_needed?: false,
    permanent?: false,
    revoked?: false,
    raw: nil
  ]

  @type t :: %__MODULE__{
          link: String.t(),
          title: String.t() | nil,
          creator_id: integer() | nil,
          expires_at: DateTime.t() | nil,
          usage_limit: pos_integer() | nil,
          usage: non_neg_integer() | nil,
          request_needed?: boolean(),
          permanent?: boolean(),
          revoked?: boolean(),
          raw: map() | nil
        }

  @doc """
  Builds an invite from a TL `ExportedChatInvite`; `nil` for any other kind (a public chat's
  `chatInvitePublicJoinRequests`).

  ## Examples

      iex> invite = Telixir.Invite.from_tl(%{_: :chatInviteExported, link: "https://t.me/+abc",
      ...>   admin_id: 1, date: 0, expire_date: 1_700_000_000, usage_limit: 5})
      iex> {invite.link, invite.expires_at, invite.usage_limit, invite.revoked?}
      {"https://t.me/+abc", ~U[2023-11-14 22:13:20Z], 5, false}

  """
  @spec from_tl(map()) :: t() | nil
  def from_tl(%{_: :chatInviteExported, link: link} = invite) do
    %__MODULE__{
      link: link,
      title: Map.get(invite, :title),
      creator_id: Map.get(invite, :admin_id),
      expires_at: date(Map.get(invite, :expire_date)),
      usage_limit: Map.get(invite, :usage_limit),
      usage: Map.get(invite, :usage),
      request_needed?: Map.get(invite, :request_needed) == true,
      permanent?: Map.get(invite, :permanent) == true,
      revoked?: Map.get(invite, :revoked) == true,
      raw: invite
    }
  end

  def from_tl(_other), do: nil

  defp date(nil), do: nil
  defp date(unix), do: DateTime.from_unix!(unix)
end
