defmodule PerimetrCloud.WindowsTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.{Refused, System}

  @moduletag :windows
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Elixir.System.get_env("SystemRoot", "C:/Windows") |> String.replace("\\", "/")

    %{
      dir: Path.expand(dir),
      cmd: root <> "/System32/cmd.exe",
      find: root <> "/System32/findstr.exe",
      powershell: root <> "/System32/WindowsPowerShell/v1.0/powershell.exe"
    }
  end

  test "programs do not see our environment", %{cmd: cmd} do
    Elixir.System.put_env("PERIMETR_SECRET_138", "x")
    on_exit(fn -> Elixir.System.delete_env("PERIMETR_SECRET_138") end)
    {out, 0} = System.run(cmd, ["/c", "set"], env: [{"GIVEN", "1"}])
    refute out =~ "PERIMETR_SECRET_138"
    assert out =~ "GIVEN=1"
  end

  test "programs cannot wait for a terminal", %{find: find} do
    assert {"", 1} = System.run(find, ["x"], timeout: 5000)
  end

  test "the time limit also ends what the program started", %{dir: dir, cmd: cmd} do
    late = script(dir, "late.cmd", "ping -n 4 127.0.0.1 >nul\necho x>\"%~dp0late.txt\"")

    first =
      script(dir, "first.cmd", "echo a\nstart /b cmd /c \"#{late}\"\nping -n 30 127.0.0.1 >nul")

    started = Elixir.System.monotonic_time(:millisecond)
    assert {"a" <> _, :timeout} = System.run(cmd, ["/c", first], timeout: 1000)
    assert Elixir.System.monotonic_time(:millisecond) - started < 5000
    Process.sleep(5000)
    refute File.exists?(Path.join(dir, "late.txt"))
  end

  test "arguments arrive unchanged", %{dir: dir, powershell: powershell} do
    file = Path.join(dir, "args.ps1")

    File.write!(
      file,
      "[IO.File]::WriteAllLines((Join-Path $PSScriptRoot 'args.txt'), [string[]]$args)\r\n"
    )

    given = ["with space", "кириллица", "a\"b", "tail x\\", "c:\\a\\b", "100%", "a&b"]
    head = ~w(-NoProfile -ExecutionPolicy Bypass -File)
    assert {_, 0} = System.run(powershell, head ++ [file | given])

    assert dir |> Path.join("args.txt") |> File.read!() |> String.split("\r\n", trim: true) ==
             given
  end

  test "output is appended to a log", %{dir: dir, cmd: cmd} do
    log = Path.join(dir, "журнал.log")
    both = script(dir, "both.cmd", "echo out\necho err 1>&2")
    for _ <- 1..2, do: assert({"", 0} = System.run(cmd, ["/c", both], log: log))
    text = File.read!(log)
    assert length(String.split(text, "out")) == 3
    assert length(String.split(text, "err")) == 3
  end

  test "errors are reported only when asked for", %{dir: dir, cmd: cmd} do
    broken = script(dir, "broken.cmd", "echo broken 1>&2\nexit 3")
    assert {"", 3} = System.run(cmd, ["/c", broken])
    error = assert_raise Refused, fn -> System.run!(cmd, ["/c", broken]) end
    assert error.message =~ "broken" and error.message =~ "3"
  end

  test "a missing program is an answer, not a crash" do
    assert {_, 127} = System.run("C:/no/such/program.exe", [])
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "@echo off\r\n" <> String.replace(body, "\n", "\r\n") <> "\r\n")
    String.replace(path, "/", "\\")
  end
end
