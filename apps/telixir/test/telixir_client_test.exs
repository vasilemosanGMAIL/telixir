defmodule TelixirClientTest do
  use ExUnit.Case, async: true

  test "module is documented" do
    assert {:docs_v1, _anno, :elixir, _format, %{}, _meta, _docs} =
             Code.fetch_docs(Telixir.Client)
  end
end
