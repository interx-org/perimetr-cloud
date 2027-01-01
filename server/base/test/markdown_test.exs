defmodule PerimetrBase.MarkdownTest do
  use ExUnit.Case, async: true

  test "the scripts of the pages never build markup from text" do
    for name <- ~w(markdown text picture guest) do
      source = File.read!("priv/#{name}.js")

      refute source =~
               ~r/innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval\(|localStorage/

      refute source =~ ~r/\p{Cyrillic}/u
    end
  end
end
