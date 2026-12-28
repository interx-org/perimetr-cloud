defmodule PerimetrBase.MarkdownTest do
  use ExUnit.Case, async: true

  # The preview is a script of the browser. Its own checks run where Node is present.
  @node System.find_executable("node")
  @tag skip: if(!@node, do: "needs Node")
  test "Markdown becomes page nodes from a fixed set, never markup" do
    assert {"ok\n", 0} =
             System.cmd(@node, ["test/js/markdown.mjs"], stderr_to_stdout: true)
  end

  test "the scripts of the pages never build markup from text" do
    for name <- ~w(markdown text picture) do
      source = File.read!("priv/#{name}.js")

      refute source =~
               ~r/innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval\(|localStorage/

      refute source =~ ~r/\p{Cyrillic}/u
    end
  end
end
