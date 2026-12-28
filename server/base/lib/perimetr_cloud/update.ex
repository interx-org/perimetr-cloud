defmodule PerimetrCloud.Update do
  @moduledoc """
  Replaces the running build. The code of the NEW build does this.

  A copy comes first. When the new build does not become ready, the previous
  unit files, record and build return; the server refuses unknown data before
  changing it, so the previous build continues on the same data.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Files, Install, Refused, System}
  alias PerimetrCloud.Office.Vendor

  def run(cfg, revision) do
    state = Install.state(cfg)
    builds = [cfg["revision"], revision]
    new = %{cfg | "revision" => revision}

    need!(
      not File.exists?(Path.join(state, "data/setup.code")),
      "finish the first setup before updating"
    )

    need!(revision!(state) in builds, "the data belongs to another build")
    # Kept word for word: the previous build may have other unit files than ours.
    before = Install.units(cfg)
    running = List.keymember?(before, ".service", 0)
    if running, do: Install.systemctl!(["stop", Install.service(cfg)])

    try do
      {:ok, copy} = System.part(:backup).create(state, cfg["copies"])
      IO.puts("Copy ready: " <> copy)
    rescue
      error ->
        if running, do: Install.launch!(cfg)
        reraise error, __STACKTRACE__
    end

    try do
      set_revision!(state, builds, revision)

      if running do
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
      error -> back!(cfg, state, builds, before, error)
    end

    prune(cfg, builds)
  end

  defp back!(cfg, state, builds, before, error) do
    reason = if is_exception(error, Refused), do: error.message, else: inspect(error.__struct__)
    Install.host().systemctl(["stop", Install.service(cfg)])
    set_revision!(state, builds, cfg["revision"])
    Install.put_units!(cfg, before)

    result =
      if List.keymember?(before, ".service", 0) do
        Install.launch!(cfg)
        # The previous build may be older than the engine's own report.
        Install.host().wait_ready(cfg, :site)
      end

    outcome =
      case result do
        nil -> "nothing was changed"
        :ok -> "the previous version is running"
        _ -> "the previous version did NOT start; the last copy is in the copies folder"
      end

    raise Refused, "update failed (#{reason}); #{outcome}"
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
