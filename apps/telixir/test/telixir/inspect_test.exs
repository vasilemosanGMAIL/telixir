defmodule Telixir.InspectTest do
  # What inspect/1 (and so a log line with it) must never show: phone numbers in raw TL
  # answers, and invite links, which let anyone in.
  use ExUnit.Case, async: true

  @phone "31612345678"
  @link "https://t.me/+AbCdEf123456"

  test "a Telixir.ChatInfo shows neither its raw answer nor its invite link" do
    raw = %{_: :"users.userFull", users: [%{_: :user, id: 7, phone: @phone, access_hash: 99}]}
    info = %Telixir.ChatInfo{about: "Rentals", invite_link: @link, raw: raw}

    shown = inspect(info, limit: :infinity)
    assert shown =~ "Rentals"
    refute shown =~ @phone
    refute shown =~ @link
    assert info.invite_link == @link
  end

  test "a Telixir.Invite doesn't show its link" do
    invite = %Telixir.Invite{link: @link, title: "Viewings"}

    shown = inspect(invite, limit: :infinity)
    assert shown =~ "Viewings"
    refute shown =~ @link
  end
end
