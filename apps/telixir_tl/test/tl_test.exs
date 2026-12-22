defmodule TLTest do
  use ExUnit.Case, async: true

  doctest_file("README.md")

  test "module is documented" do
    assert {:docs_v1, _anno, :elixir, _format, %{}, _meta, _docs} =
             Code.fetch_docs(Telixir.TL)
  end
end
