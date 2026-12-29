defmodule PerimetrCloud.Office.Container do
  @moduledoc """
  Runs the programs of the editor on Windows apart from everything else of this user.

  They run in an AppContainer without any capability: no network, no files of the
  user, only the system and `:app`, read-only, and `:work`. A named job holds the
  limits and ends everything together with the helper, see `native/container.cs`.

  Nothing outside reaches the loopback address of a container, so the helper passes
  bytes between it and us. Other users of this computer can connect to a loopback
  port, unlike to our socket folder on Ubuntu. Each direction has its own secret,
  sent first on every connection and given to the helper through its input only.
  """
  alias PerimetrCloud.{Files, Refused, System}

  @limits ~w(memory processor processes)

  @doc "The container and the job of one installation. Nothing else has this name."
  def name(home),
    do: "perimetr-office-" <> String.slice(Files.sha256("perimetr-office:" <> home), 0, 32)

  @doc """
  Another name of `:work` while the program of `open/3` runs.

  Node.js looks at every folder above a file before it copies there, and the
  container may not see those of the user. Above this name there are none.
  """
  def device(home), do: "\\\\?\\" <> name(home)

  @doc "A secret of 64 characters for one direction."
  def secret, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  @doc "A loopback port that is free now. The container shares the numbers with us."
  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, exclusiveaddruse: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  @doc """
  Starts `command` and returns `{port, {number, secret}}`: the port of the program
  and where the engine answers, on 127.0.0.1 after the secret.

  Options: `:work`, `:app`, `:cd`, `:env`, `:engine` (where the program listens
  inside), `:inside` (where it reaches us) and `:gateway`, our `{number, secret}`.
  The programs run until the command ends, `stop/1` is called or we are gone.
  """
  def open(home, opts, command) do
    {gateway, theirs} = opts[:gateway]
    ours = secret()

    port =
      System.assist(arguments(name(home), opts, [opts[:engine], opts[:inside], gateway], command))

    Port.command(port, [ours, " ", theirs, "\n"])

    receive do
      {^port, {:data, "port " <> rest}} ->
        {number, "\n" <> more} = Integer.parse(rest)
        # The program may have spoken already.
        if more != "", do: send(self(), {port, {:data, more}})
        {port, {number, ours}}

      {^port, {:data, text}} ->
        close(port)
        raise Refused, "the editor could not be isolated: " <> String.slice(text, 0, 300)

      {^port, {:exit_status, status}} ->
        raise Refused, "the editor could not be isolated (#{status})"
    after
      60_000 ->
        close(port)
        raise Refused, "the editor could not be isolated in time"
    end
  end

  @doc """
  Runs a short program until it ends, see `System.run/3`.

  It has a container of its own, so it cannot reach the running editor either.
  """
  def once(home, opts, command, run \\ []),
    do: System.run(System.helper(), arguments(short(home), opts, [0, 0, 0], command), run)

  @doc "Ends everything in the container of this installation, also after a crash."
  def stop(home) do
    case System.run(System.helper(), ["halt", x(name(home))], merge: true) do
      {_, 0} -> :ok
      {output, _} -> {:error, String.trim(output)}
    end
  end

  @doc "The limits that Windows does not keep for the running editor."
  def unlimited(home) do
    case System.run(System.helper(), ["limits", x(name(home))]) do
      {output, 0} -> @limits -- String.split(output)
      _ -> @limits
    end
  end

  @doc "Removes a folder that the editor could write to. Links in it are not followed."
  def erase(folder) do
    case System.run(System.helper(), ["erase", x(folder)], merge: true) do
      {_, 0} -> :ok
      {output, _} -> {:error, String.trim(output)}
    end
  end

  @doc "Removes what Windows keeps about the container, for an uninstallation."
  def forget(home) do
    for name <- [name(home), short(home)],
        do: System.run(System.helper(), ["forget", x(name)], merge: true)

    :ok
  end

  defp short(home), do: name(home) <> "-once"

  defp arguments(name, opts, ports, command) do
    env = Enum.map_join(opts[:env] || [], "\n", fn {name, value} -> name <> "=" <> value end)
    texts = [name, opts[:work] || "", opts[:app] || "", env, opts[:cd] || ""]

    ["contain" | Enum.map(texts, &x/1)] ++
      Enum.map(ports, &to_string/1) ++ Enum.map(command, &x/1)
  end

  defp close(port), do: if(Port.info(port), do: Port.close(port))
  defp x(text), do: "x" <> Base.encode64(text)
end
