defmodule PerimetrCloud.Update do
  @moduledoc """
  Replaces the running build. The code of the NEW build does this.

  A copy comes first. When the new build does not become ready, the previous
  unit files, record and build return; the server refuses unknown data before
  changing it, so the previous build continues on the same data.

  Until whoever updates is content with the new build, `update-trial.json` is there:
  see `trial/2`. So is `update-previous.json` with the previous unit files, because an
  update that was cut off leaves those of the new build in their place.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Install, Nightly, Refused, Runtime, System}
  alias PerimetrCloud.Office.Vendor

  @request "service/update.json"
  @failed "service/update-failed.txt"
  @trial "update-trial.json"
  @previous "update-previous.json"
  # Nobody waits longer for a new build: 15 minutes here, some 10 the installer of Windows.
  @patience 20 * 60
  # A return first stops the new build, and on a Mac that waits for a copy, two hours at most.
  @returning 3 * 60 * 60

  @doc """
  The same without systemd. The installer has replaced the programs and names both
  builds in `service/update.json`; the starting service copies and moves its data.
  With `back` the installer returns to the previous build, and the copy exists.
  """
  def take!(home, revision) do
    path = Path.join(home, @request)
    if File.exists?(path), do: take!(home, path, revision)
    :ok
  end

  defp take!(home, path, revision) do
    state = Path.join(home, "state")
    old = revision!(state)
    asked = path |> Files.read!(4096) |> Jason.decode!()

    if old != revision do
      need!(
        asked["from"] == Install.build(old) and asked["to"] == Install.build(revision),
        "the request of the installer names other builds"
      )

      Runtime.existing!(state, old)
      # The reason of an earlier attempt; a return keeps it for the person.
      unless asked["back"] == true, do: File.rm(Path.join(home, @failed))

      # Before the first login there is nothing to lose.
      unless asked["back"] == true or File.exists?(Path.join(state, "data/setup.code")) do
        {:ok, copy} = System.part(:backup).create(state, Nightly.folder!(home))
        IO.puts("Copy before the update: " <> Path.basename(copy))
      end

      set_revision!(state, [old], revision)
    end

    # Also when the data came from another computer just now, and has this build already.
    unless asked["back"] == true, do: try!(home, revision)
    File.rm!(path)
  rescue
    error in Refused ->
      failed!(home, error.message, __STACKTRACE__)

    error ->
      failed!(home, "the update failed: #{inspect(error.__struct__)}", __STACKTRACE__)
  end

  # The installer reads this and returns to the previous build.
  defp failed!(home, message, trace) do
    File.write(Path.join(home, @failed), message)
    reraise Refused, [message: message], trace
  end

  ## The new build on trial

  @doc """
  Whether `revision` is still on trial, `nil` when it is not.

  The previous build may return and cannot read everything that a newer one writes. Its own
  data it finds in order, but not what has left for other computers, so nothing leaves before
  the trial is over, see `PerimetrCloud.Handover`. `run/2` tells the end, and the installer
  of Windows by emptying the file. When neither can be waiting any more, because the computer
  or the update was cut off, this is `:left`: then the service decides itself. The time for
  that stands in the file when it is another one than usual.
  """
  def trial(home, revision) do
    with {:ok, raw} <- File.read(trial_path(home)),
         {:ok, %{"to" => ^revision, "at" => at} = mark} when is_integer(at) <- Jason.decode(raw) do
      wait = if is_integer(mark["wait"]), do: mark["wait"], else: @patience
      if (Elixir.System.os_time(:second) - at) in 0..wait//1, do: :waited, else: :left
    else
      _ -> nil
    end
  end

  @doc "The end of the trial: the new build stays."
  def accept(home), do: File.rm(trial_path(home))

  @doc """
  The same when nobody waited for it: the service finishes what `run/2` has begun.

  First the settings, because the next update returns to the build that they name. Only then
  what was kept of the previous build may go, and the mark of the trial last: without it the
  data leaves for the other computers. Cut off in between, all this is done once more.

  `false` when somebody waits after all: the return to the previous build has begun.
  """
  def finish(home, revision), do: trial(home, revision) != :waited and finished(home, revision)

  defp finished(home, revision) do
    # On Windows the installer knows the build; the settings there do not name any.
    with true <- File.regular?(Path.join(home, "config.json")),
         %{"revision" => former} = cfg when former != revision <- Install.load!(home) do
      new = %{cfg | "revision" => revision}
      # A server that was no service before the update has no timer yet.
      if match?(%{units: []}, previous(cfg)), do: Install.services().after_start!(new)
      Install.save!(new)
    end

    File.rm(previous_path(home))
    accept(home)
    true
  end

  defp try!(home, revision, wait \\ @patience) do
    mark = %{to: revision, at: Elixir.System.os_time(:second), wait: wait}
    Files.atomic!(trial_path(home), Jason.encode!(mark))
  end

  # The installer of Windows writes into its own folder only.
  defp trial_path(home) do
    service = Path.join(home, "service")
    Path.join(if(File.dir?(service), do: service, else: home), @trial)
  end

  ## With a command of the server

  def run(cfg, revision) do
    state = Install.state(cfg)
    new = %{cfg | "revision" => revision}

    need!(
      not File.exists?(Path.join(state, "data/setup.code")),
      "finish the first setup before updating"
    )

    data = revision!(state)
    now = Install.units(cfg)
    kept = previous(cfg)
    builds = [cfg["revision"], revision | if(kept, do: kept.tried, else: [])]
    need!(data in builds, foreign(cfg, now, data))
    before = before(cfg, now, kept)
    running = Install.installed?(now)

    if before == nil do
      IO.puts("""
      An earlier update was cut off, and nothing is left of how the previous version was started.
      If this update does not succeed, the previous version cannot return; the new one stays.
      """)
    end

    if running, do: stop!(cfg)

    try do
      {:ok, copy} = System.part(:backup).create(state, cfg["copies"])
      IO.puts("Copy ready: " <> copy)
    rescue
      error ->
        # What an earlier update left between two builds does not start, a return does.
        if running and before != nil and builds(now) != [Install.build(data)],
          do: back!(cfg, new, builds, before, error)

        if running, do: Install.launch!(cfg)
        reraise error, __STACKTRACE__
    end

    service = before == nil or Install.installed?(before)

    try do
      if before, do: keep!(cfg, before, builds)
      # First the data. Cut off in between it names a build that no unit file starts yet; the
      # other way round the build of an earlier attempt, which works, would lose its own mark.
      set_revision!(state, builds, revision)
      # A service that is new here is stopped by `Install.start!` when it does not get ready.
      try!(cfg["home"], revision, if(service, do: @patience, else: @returning))

      if service do
        Install.write_units!(new)
        Install.launch!(new)

        with {:error, reason} <- Install.host().wait_ready(new, :all),
             do: raise(Refused, reason)

        Install.write_profile!(new)
        Install.save!(new)
      else
        Install.start!(new)
      end
    rescue
      error ->
        if before,
          do: back!(cfg, new, builds, before, error),
          else: stay!(new, builds, error)
    end

    File.rm(previous_path(cfg["home"]))
    accept(cfg["home"])
    prune(cfg, [cfg["revision"], revision])
  end

  # Until it has stopped, the service may still finish an earlier update itself.
  defp stop!(cfg) do
    Install.stop!(cfg)

    if Install.load!(cfg["home"])["revision"] != cfg["revision"] do
      Install.launch!(cfg)
      raise Refused, "an earlier update has just finished by itself; run the update again"
    end
  end

  # From here on the new build cannot pass any more, however long it goes on running. When
  # this is cut off, the next update or, after that time, the service itself brings it to an end.
  # It is the one that the data names: that of an earlier attempt when there was no copy.
  defp back!(cfg, new, builds, before, error) do
    data = revision!(Install.state(cfg))
    unless data == cfg["revision"] or passed?(new), do: try!(cfg["home"], data, @returning)
    Install.stop_quietly(cfg)

    # Its data is not taken away from a service that runs.
    need!(
      Install.active(cfg) != "active",
      "update failed (#{reason(error)}); the new version cannot be stopped now, a copy may be " <>
        "running; it goes on, run the update again later"
    )

    # In the very moment before: the previous build may not be able to read the place now.
    if passed?(new), do: stay!(new, builds, error)
    set_revision!(Install.state(cfg), builds, cfg["revision"])
    Install.put_units!(cfg, before)
    # The command of the new build may be there already, its settings are not.
    Install.save!(cfg)

    result =
      if Install.installed?(before) do
        Install.launch!(cfg)
        # The previous build may be older than the engine's own report.
        Install.host().wait_ready(cfg, :site)
      end

    File.rm(previous_path(cfg["home"]))
    accept(cfg["home"])

    outcome =
      case result do
        nil -> "nothing was changed"
        :ok -> "the previous version is running"
        _ -> "the previous version did NOT start; the last copy is in the copies folder"
      end

    raise Refused, "update failed (#{reason(error)}); #{outcome}"
  end

  # Whether the service has finished the update itself, see `finish/2`.
  defp passed?(new) do
    Install.load!(new["home"])["revision"] == new["revision"] and
      trial(new["home"], new["revision"]) == nil
  end

  # Data and unit files name one build again, so the next attempt finds it in order.
  defp stay!(new, builds, error) do
    Install.stop_quietly(new)
    set_revision!(Install.state(new), builds, new["revision"])
    Install.write_units!(new)
    Install.launch!(new)

    outcome =
      case Install.host().wait_ready(new, :site) do
        :ok -> "the new version is running"
        _ -> "the new version did NOT start; the last copy is in the copies folder"
      end

    raise Refused,
          "update failed (#{reason(error)}); the previous version cannot return; " <>
            outcome <> "; run the update again"
  end

  defp reason(error),
    do: if(is_exception(error, Refused), do: error.message, else: inspect(error.__struct__))

  ## The unit files of the previous build

  # Word for word: the previous build may have other unit files than ours and not know our
  # commands. An empty list: there was no service. `nil`: an update without this record was
  # cut off, and nobody knows them any more.
  defp before(cfg, now, kept) do
    cond do
      # Removed by a person after the update was cut off, or never there.
      not Install.installed?(now) -> []
      kept != nil and kept.units != [] -> kept.units
      builds(now) == [Install.build(cfg["revision"])] -> now
      kept != nil -> []
      true -> nil
    end
  end

  defp builds(units) do
    named = ~r"/releases/([0-9a-f]{12})/"
    Enum.uniq(for {_, text} <- units, [_, build] <- Regex.scan(named, text), do: build)
  end

  # It belongs to the build that the settings name; that of another update is an old one.
  defp previous(cfg) do
    with {:ok, raw} <- File.read(previous_path(cfg["home"])),
         {:ok, %{"units" => units, "tried" => tried} = kept} <- Jason.decode(raw),
         true <- {kept["revision"], kept["service"]} == {cfg["revision"], Install.service(cfg)} do
      %{units: Map.to_list(units), tried: tried}
    else
      _ -> nil
    end
  end

  defp keep!(cfg, before, [_ | tried]) do
    kept = %{revision: cfg["revision"], service: Install.service(cfg)}
    kept = Map.merge(kept, %{units: Map.new(before), tried: Enum.uniq(tried)})
    Files.atomic!(previous_path(cfg["home"]), Jason.encode!(kept))
  end

  defp previous_path(home), do: Path.join(home, @previous)

  defp foreign(cfg, now, data) do
    build = Install.build(data)

    if builds(now) == [build],
      do:
        "an earlier update to the build #{build} was cut off; nothing was changed now. Finish " <>
          "that one first: #{cfg["home"]}/releases/#{build}/bin/perimetr install",
      else: "the data belongs to another build"
  end

  def set_revision!(state, allowed, revision) do
    need!(revision!(state) in allowed, "the data belongs to another build")
    path = Path.join(state, "installation.json")
    meta = path |> Files.read!(4096) |> Jason.decode!()
    Files.atomic!(path, Jason.encode!(%{meta | "revision" => revision}))
  end

  defp revision!(state) do
    meta = state |> Path.join("installation.json") |> Files.read!(4096) |> Jason.decode!()
    meta["revision"]
  end

  # The previous build stays for a return by hand; older ones go.
  defp prune(cfg, builds) do
    releases = Path.join(cfg["home"], "releases")
    keep = Enum.map(builds, &Install.build/1)

    for name <- if(File.dir?(releases), do: File.ls!(releases), else: []),
        name =~ ~r/\A[0-9a-f]{12}\z/ and name not in keep,
        do: File.rm_rf!(Path.join(releases, name))

    Vendor.prune(cfg["home"])
  end
end
