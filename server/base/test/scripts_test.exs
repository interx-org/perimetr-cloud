defmodule PerimetrBase.ScriptsTest do
  @moduledoc """
  The checks of the scripts of our pages. They need Node, but no browser. On a machine without
  it they are skipped, and the result says so.
  """
  use ExUnit.Case, async: true

  @node System.find_executable("node")
  @scripts for path <- Path.wildcard(Path.join(__DIR__, "**/*.mjs")),
               # The others are parts of these.
               File.read!(path) =~ ~r/^import (test|assert) from /m,
               do: Path.relative_to(path, __DIR__)

  unless @node,
    do:
      IO.puts(:stderr, "\n!!! No Node here: #{length(@scripts)} checks of scripts are SKIPPED\n")

  for script <- @scripts do
    @tag skip: if(!@node, do: "needs Node")
    @tag timeout: 120_000
    test script do
      {output, status} =
        System.cmd("node", ["--test", Path.join(__DIR__, unquote(script))],
          stderr_to_stdout: true
        )

      assert status == 0, output
    end
  end

  test "every script is found" do
    assert Enum.sort(@scripts) ==
             ~w(drive_upload.mjs file_text.mjs guest_upload.mjs js/markdown.mjs
                office_keep_letters.mjs office_limit.mjs office_pictures.mjs office_watch.mjs)
  end
end
