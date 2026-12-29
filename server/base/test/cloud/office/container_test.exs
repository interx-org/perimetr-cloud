defmodule PerimetrCloud.Office.ContainerTest do
  # With real containers of this Windows.
  use ExUnit.Case, async: false
  alias PerimetrCloud.Files
  alias PerimetrCloud.Office.Container

  @moduletag :windows
  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  @all ~w(memory processor processes)
  @size 300_000

  setup %{tmp_dir: dir} do
    home = Path.expand(dir)
    for name <- ~w(state work app), do: Files.mkdir!(Path.join(home, name))
    File.write!(Path.join(home, "state/secret"), "secret")
    File.write!(Path.join(home, "app/program"), "program")

    on_exit(fn ->
      Container.stop(home)
      Container.forget(home)
    end)

    root = System.get_env("SystemRoot") |> String.replace("\\", "/")

    %{
      home: home,
      opts: [work: Path.join(home, "work"), app: Path.join(home, "app")],
      cmd: root <> "/System32/cmd.exe",
      powershell: root <> "/System32/WindowsPowerShell/v1.0/powershell.exe"
    }
  end

  test "only the system and the given folders are open", ctx do
    System.put_env("PERIMETR_SECRET_138", "x")
    on_exit(fn -> System.delete_env("PERIMETR_SECRET_138") end)

    file =
      script(ctx, "look.cmd", """
      type "#{win(ctx.home)}\\state\\secret"
        type "#{win(ctx.home)}\\app\\program"
      echo x>"#{win(ctx.home)}\\app\\new" && echo written app
      echo x>"#{win(ctx.home)}\\app\\program" && echo changed app
      echo own>"#{win(ctx.home)}\\work\\own" && echo written work
      echo t>"%TEMP%\\temporary" && echo written temp
      set
      """)

    opts = ctx.opts ++ [env: [{"GIVEN", "a b"}]]
    {text, 0} = Container.once(ctx.home, opts, [ctx.cmd, "/c", "call", file])

    refute text =~ "secret"
    refute text =~ "written app"
    refute text =~ "changed app"
    assert text =~ "program"
    assert text =~ "written work"
    assert text =~ "written temp"
    assert text =~ "GIVEN=a b"
    refute text =~ "PERIMETR_SECRET_138"
    refute text =~ ~r/^USERNAME=/m
    assert File.read!(Path.join(ctx.home, "work/own")) =~ "own"
    assert File.read!(Path.join(ctx.home, "app/program")) == "program"
  end

  test "folders of the user cannot be listed", ctx do
    # "dir" fails in a container for every folder, so it would prove nothing.
    file = Path.join(ctx.opts[:app], "list.ps1")

    File.write!(file, """
    param([string[]]$folders)
    foreach ($folder in $folders) {
      try { "listed " + [IO.Directory]::GetFileSystemEntries($folder).Length } catch { 'refused' }
    }
    """)

    list = fn folder ->
      command =
        [ctx.powershell | ~w(-NoProfile -ExecutionPolicy Bypass -File)] ++
          [win(file), win(folder)]

      {text, 0} = Container.once(ctx.home, ctx.opts, command)
      String.trim(text)
    end

    assert list.(ctx.opts[:app]) == "listed 2"
    assert list.(System.user_home!()) == "refused"
    assert list.(Path.join(ctx.home, "state")) == "refused"
  end

  test "the exit code and the time limit arrive", ctx do
    assert {_, 5} = Container.once(ctx.home, ctx.opts, [ctx.cmd, "/c", "exit 5"])
    sleep = [ctx.powershell, "-NoProfile", "-Command", "Start-Sleep 60"]
    assert {_, :timeout} = Container.once(ctx.home, ctx.opts, sleep, timeout: 3000)
  end

  test "bytes pass in both directions, only with the secret", ctx do
    {port, {number, secret}, gateway, theirs} = serve(ctx)
    assert Container.unlimited(ctx.home) == []

    # To the engine and back, more than any buffer holds.
    assert byte_size(ask(number, secret, "big")) == @size

    # From the engine to us. We answer once and close.
    task =
      Task.async(fn ->
        {:ok, peer} = :gen_tcp.accept(gateway, 20_000)
        {:ok, ^theirs} = :gen_tcp.recv(peer, 64, 5000)
        {:ok, "hello\n"} = :gen_tcp.recv(peer, 6, 5000)
        :ok = :gen_tcp.send(peer, String.duplicate("b", @size))
        :gen_tcp.close(peer)
      end)

    assert ask(number, secret, "ask hello") == String.duplicate("b", @size)
    Task.await(task)

    # Nobody else on this computer is let through.
    assert ask(number, Container.secret(), "big") == ""
    assert ask(number, theirs, "big") == ""

    # Several at a time.
    sizes =
      1..20
      |> Task.async_stream(fn _ -> byte_size(ask(number, secret, "big")) end,
        max_concurrency: 20,
        timeout: 60_000
      )
      |> Enum.map(&elem(&1, 1))

    assert sizes == List.duplicate(@size, 20)

    # The container has no way around us.
    {:ok, foreign} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, open} = :inet.port(foreign)
    assert ask(number, secret, "try 127.0.0.1 #{open}") == "closed"
    assert ask(number, secret, "try 1.1.1.1 443") == "closed"
    Port.close(port)
  end

  test "a stop ends every process, and only ours", ctx do
    other = Path.join(ctx.home, "other")
    for name <- ["", "work"], do: Files.mkdir!(Path.join(other, name))

    on_exit(fn ->
      Container.stop(other)
      Container.forget(other)
    end)

    {port, _, _, _} = serve(ctx)

    {_, _, _, _} =
      serve(%{ctx | home: other, opts: [work: other <> "/work", app: ctx.opts[:app]]})

    assert Container.name(ctx.home) != Container.name(other)

    assert Container.stop(ctx.home) == :ok
    assert_receive {^port, {:exit_status, _}}, 5000
    assert Container.unlimited(ctx.home) == @all
    assert Container.unlimited(other) == []
    # Nothing to stop is no error.
    assert Container.stop(ctx.home) == :ok
  end

  test "nothing stays alive when the helper is killed", ctx do
    {port, _, _, _} = serve(ctx)
    {:os_pid, pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("taskkill", ["/F", "/PID", to_string(pid)], stderr_to_stdout: true)
    wait_for(fn -> Container.unlimited(ctx.home) == @all end)
  end

  test "links in a folder of the editor lead nowhere", ctx do
    work = ctx.opts[:work]
    link = work <> "/link"
    File.mkdir!(Path.join(ctx.home, "plain"))
    File.write!(Path.join(ctx.home, "plain/secret"), "secret")
    make = "mklink /J \"#{win(link)}\" \"#{win(ctx.home)}\\plain\""
    file = script(ctx, "link.cmd", make)
    # Made by us: whether the editor may make one does not matter then.
    {_, 0} = System.cmd(ctx.cmd, ["/c", file], stderr_to_stdout: true)
    assert File.read!(link <> "/secret") == "secret"

    body = "type \"#{win(link)}\\secret\"\ntype \"#{win(ctx.home)}\\app\\program\""
    read = script(ctx, "read.cmd", body)
    {text, 0} = Container.once(ctx.home, ctx.opts, [ctx.cmd, "/c", "call", read])
    assert text =~ "program"
    refute text =~ "secret"

    assert Container.erase(work) == :ok
    refute File.exists?(work)
    assert File.read!(Path.join(ctx.home, "plain/secret")) == "secret"
  end

  ## A small engine

  defp serve(ctx) do
    {:ok, gateway} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, back} = :inet.port(gateway)
    [engine, inside, theirs] = [Container.free_port(), Container.free_port(), Container.secret()]
    file = Path.join(ctx.opts[:app], "engine.ps1")

    unless File.exists?(file), do: File.write!(file, engine_script())

    opts = ctx.opts ++ [engine: engine, inside: inside, gateway: {back, theirs}]
    head = [ctx.powershell | ~w(-NoProfile -ExecutionPolicy Bypass -File)]

    {port, {number, secret}} =
      Container.open(ctx.home, opts, head ++ [file, "#{engine}", "#{inside}"])

    up(port, "")
    {port, {number, secret}, gateway, theirs}
  end

  defp up(port, text) do
    unless text =~ "up" do
      receive do
        {^port, {:data, data}} -> up(port, text <> data)
        {^port, {:exit_status, status}} -> flunk("ended with #{status}: #{text}")
      after
        60_000 -> flunk("not up: " <> text)
      end
    end
  end

  defp engine_script do
    """
    param([int]$engine, [int]$inside)
    $ErrorActionPreference = 'Stop'
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $engine)
    $listener.Start()
    'up'
    while ($true) {
      $client = $listener.AcceptTcpClient()
      try {
        $stream = $client.GetStream()
        $line = (New-Object IO.StreamReader($stream)).ReadLine()
        if ($line -like 'ask *') {
          $other = New-Object Net.Sockets.TcpClient('127.0.0.1', $inside)
          $out = $other.GetStream()
          $bytes = [Text.Encoding]::ASCII.GetBytes($line.Substring(4) + "`n")
          $out.Write($bytes, 0, $bytes.Length)
          $out.CopyTo($stream)
          $other.Close()
        } elseif ($line -like 'try *') {
          $part = $line.Split(' ')
          $other = New-Object Net.Sockets.TcpClient
          $answer = 'closed'
          try { if ($other.ConnectAsync($part[1], [int]$part[2]).Wait(3000)) { $answer = 'open' } } catch { }
          $other.Close()
          $bytes = [Text.Encoding]::ASCII.GetBytes($answer)
          $stream.Write($bytes, 0, $bytes.Length)
        } elseif ($line -eq 'big') {
          $bytes = [Text.Encoding]::ASCII.GetBytes('a' * #{@size})
          $stream.Write($bytes, 0, $bytes.Length)
        }
      } catch { } finally { $client.Close() }
    }
    """
  end

  defp ask(number, secret, line) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, number, [:binary, active: false], 5000)
    :gen_tcp.send(socket, [secret, line, "\n"])
    all(socket, "")
  end

  defp all(socket, text) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, data} -> all(socket, text <> data)
      {:error, :timeout} -> flunk("no end after #{byte_size(text)} bytes")
      {:error, _} -> text
    end
  end

  defp wait_for(check, left \\ 200) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("timeout")
      true -> Process.sleep(50) && wait_for(check, left - 1)
    end
  end

  defp script(ctx, name, body) do
    path = Path.join(ctx.opts[:app], name)

    File.write!(
      path,
      "@echo off\r\n" <> String.replace(body, "\n", "\r\n") <> "\r\nexit /b 0\r\n"
    )

    win(path)
  end

  defp win(path), do: String.replace(path, "/", "\\")
end
