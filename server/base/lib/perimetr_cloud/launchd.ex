defmodule PerimetrCloud.Launchd do
  @moduledoc """
  The user agent of a server on macOS (`~/Library/LaunchAgents`).

  Starts when the user logs in, comes back after a crash and gets three minutes
  to settle open documents and write the handover state when stopped. Nightly
  copies are made by `PerimetrCloud.Nightly` inside the running service.
  """
  alias PerimetrCloud.{Files, Install, Nightly, Refused}

  @prefix "ru.perimetr."
  @log "service.log"
  @max_log 10 * 1024 * 1024
  @stop_checks 2000
  @stop_wait 100
  @copy_wait 500
  @copy_limit 2 * 60 * 60 * 1000

  def label(cfg), do: @prefix <> cfg["name"]
  def service(cfg), do: label(cfg) <> ".plist"
  def timer?, do: false
  def installed?(units), do: List.keymember?(units, ".plist", 0)
  def where_logs(cfg), do: Path.join(cfg["home"], @log)

  def write_units!(cfg) do
    Install.check!(cfg)
    program = Path.join(Install.release(cfg), "bin/perimetr_base")
    log = where_logs(cfg)

    text = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>#{label(cfg)}</string>
      <key>ProgramArguments</key>
      <array>
        <string>#{program}</string>
        <string>start</string>
      </array>
      <key>RunAtLoad</key>
      <true/>
      <key>KeepAlive</key>
      <dict><key>SuccessfulExit</key><false/></dict>
      <key>ThrottleInterval</key>
      <integer>10</integer>
      <key>ExitTimeOut</key>
      <integer>180</integer>
      <key>Umask</key>
      <integer>63</integer>
      <key>ProcessType</key>
      <string>Interactive</string>
      <key>StandardOutPath</key>
      <string>#{log}</string>
      <key>StandardErrorPath</key>
      <string>#{log}</string>
    </dict>
    </plist>
    """

    put_units!(cfg, [{".plist", text}])
  end

  def units(cfg) do
    case File.read(plist_path(cfg)) do
      {:ok, text} -> [{".plist", text}]
      _ -> []
    end
  end

  def put_units!(cfg, texts) do
    File.mkdir_p!(host().units())
    path = plist_path(cfg)

    case List.keyfind(texts, ".plist", 0) do
      {_, text} -> Files.atomic!(path, text)
      nil -> File.rm(path)
    end

    :ok
  end

  def enable!(_cfg), do: :ok
  def after_start!(_cfg), do: :ok
  def cleanup_failed_start(cfg), do: stop_quietly(cfg)

  def launch!(cfg) do
    rotate_log(cfg["home"])
    target = target(cfg)
    if loaded?(target), do: stop!(cfg)
    launchctl!(["enable", target])
    launchctl!(["bootstrap", host().domain(), plist_path(cfg)])
    launchctl!(["kickstart", target])
  end

  def stop!(cfg) do
    after_copy!(cfg)
    target = target(cfg)

    case host().launchctl(["bootout", target]) do
      {_, code} when code in [0, 3, 36, 113] ->
        wait_gone!(target, @stop_checks)
        stop_orphan(cfg["home"])

      {output, _} ->
        fail!(["bootout", target], output)
    end
  end

  # A copy, also the nightly one, runs inside the service and would break off with it.
  # A mark without a running service is an old one: the next start removes it.
  defp after_copy!(cfg) do
    if copying?(cfg) do
      IO.puts("A copy is being made; the server stops after it")
      copy_gone!(cfg, System.monotonic_time(:millisecond) + @copy_limit)
    end
  end

  defp copy_gone!(cfg, limit) do
    if copying?(cfg) do
      if System.monotonic_time(:millisecond) > limit,
        do: raise(Refused, "a copy has been running for more than two hours; nothing was changed")

      Process.sleep(@copy_wait)
      copy_gone!(cfg, limit)
    end
  end

  defp copying?(cfg), do: Nightly.copying?(cfg["home"]) and active(cfg) == "active"

  defp stop_orphan(home) do
    if function_exported?(host(), :stop_orphan, 1),
      do: host().stop_orphan(home),
      else: PerimetrCloud.Postgres.stop_orphan(home)
  end

  def stop_quietly(cfg) do
    stop!(cfg)
  rescue
    _ -> :ok
  end

  def uninstall(cfg) do
    stop!(cfg)
    put_units!(cfg, [])
  end

  def active(cfg) do
    case host().launchctl(["print", target(cfg)]) do
      {output, 0} -> if output =~ ~r/^\s*state = running$/m, do: "active", else: "inactive"
      _ -> "inactive"
    end
  end

  def restarts(cfg) do
    with {output, 0} <- host().launchctl(["print", target(cfg)]),
         [_, runs] <- Regex.run(~r/^\s*runs = (\d+)$/m, output) do
      max(String.to_integer(runs) - 1, 0)
    else
      _ -> 0
    end
  end

  def logs(cfg, lines) do
    path = where_logs(cfg)

    if File.exists?(path) do
      all = path |> Files.read!() |> String.split("\n")
      {all, ending} = if List.last(all) == "", do: {Enum.drop(all, -1), "\n"}, else: {all, ""}

      case Enum.take(all, -String.to_integer(lines)) do
        [] -> ""
        kept -> Enum.join(kept, "\n") <> ending
      end
    else
      ""
    end
  end

  defp rotate_log(home) do
    log = Path.join(home, @log)

    case File.lstat(log) do
      {:ok, %{type: :regular, size: size}} when size > @max_log ->
        File.rename!(log, log <> ".old")

      _ ->
        :ok
    end
  end

  defp loaded?(target), do: match?({_, 0}, host().launchctl(["print", target]))

  defp wait_gone!(target, left) do
    case host().launchctl(["print", target]) do
      {_, 0} when left > 0 ->
        Process.sleep(@stop_wait)
        wait_gone!(target, left - 1)

      {_, 0} ->
        raise Refused, "the service did not stop in time: " <> target

      _ ->
        :ok
    end
  end

  defp launchctl!(args) do
    case host().launchctl(args) do
      {output, 0} -> String.trim(output)
      {output, _} -> fail!(args, output)
    end
  end

  defp fail!(args, output) do
    detail = output |> String.trim() |> String.slice(-300..-1//1)
    raise Refused, "launchctl #{Enum.join(args, " ")}: #{detail}"
  end

  defp plist_path(cfg), do: Path.join(host().units(), service(cfg))
  defp target(cfg), do: "#{host().domain()}/#{label(cfg)}"
  defp host, do: Install.host()
end
