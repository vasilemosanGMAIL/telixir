defmodule Telixir.MTProto.E2ETest do
  # Talks to Telegram's test DC 2 over the network. Excluded by default; run `mix test.e2e`.
  use ExUnit.Case, async: true

  alias Telixir.MTProto.AuthKey
  alias Telixir.MTProto.Handshake.Connection
  alias Telixir.MTProto.Session
  alias Telixir.TL.Api

  @moduletag :telegram_e2e
  @test_dc_2 {149, 154, 167, 40}

  test "creates an auth key with test DC 2" do
    assert {:ok, result} = Connection.create(@test_dc_2, 443, dc: 2, test: true)
    assert %AuthKey{key: <<_key::2048>>, id: <<_id::64>>} = result.auth_key
    assert <<_salt::64>> = result.server_salt
    assert abs(result.time_offset) < 300
  end

  test "a session gets help.getConfig from test DC 2" do
    {:ok, session} = Session.start_link(host: @test_dc_2, dc: 2, test: true)

    assert {:ok, config} = Session.invoke(session, with_layer(%{_: :"help.getConfig"}), 30_000)
    assert %{_: :config, this_dc: 2, test_mode: true, dc_options: [_first | _more]} = config
    assert_received {:telixir_mtproto, ^session, {:auth_key, %{auth_key: %AuthKey{}}}}
    assert Session.ping(session) == :ok
  end

  # Every connection's first request must say which layer and app it speaks. getConfig works
  # on the test DCs with any api_id; set TG_API_ID to use your own (my.telegram.org).
  defp with_layer(query) do
    configured = System.get_env("TG_API_ID", "1")

    api_id =
      case Integer.parse(configured) do
        {id, ""} -> id
        _other -> flunk("TG_API_ID must be your app's numeric api_id from my.telegram.org")
      end

    %{
      _: :invokeWithLayer,
      layer: Api.layer(),
      query: %{
        _: :initConnection,
        api_id: api_id,
        device_model: "telixir test",
        system_version: "test",
        app_version: "0.1.0",
        system_lang_code: "en",
        lang_pack: "",
        lang_code: "en",
        query: query
      }
    }
  end
end
