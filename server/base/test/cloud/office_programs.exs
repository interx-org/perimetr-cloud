defmodule PerimetrCloud.OfficePrograms do
  @moduledoc "A private installation folder and programs that take the place of systemd."
  import ExUnit.Callbacks, only: [on_exit: 1]
  alias PerimetrCloud.Office.Vendor

  # Starts nothing. Writes down how it was called and "runs" while its file exists.
  @systemd_run """
  #!/bin/sh
  D=$(dirname "$0")
  printf '%s\\n' "$*" >> $D/calls
  for a; do
    case $a in */local.json) [ -f "$a" ] && cp "$a" $D/config && stat -c %a "$a" > $D/config-mode ;; esac
  done
  [ -f $D/broken ] && { cat $D/config; exit 3; }
  touch $D/running
  while [ -f $D/running ]; do sleep .05; done
  """

  @systemctl """
  #!/bin/sh
  D=$(dirname "$0")
  printf '%s\\n' "$*" >> $D/calls
  case "$*" in
    *" kill "*) [ -f $D/stuck ] && { echo busy; exit 1; }
      [ -f $D/running ] || { echo "Failed to kill unit: Unit not loaded."; exit 1; }
      rm -f $D/running ;;
    *ActiveState*) [ -f $D/running ] && echo active || echo inactive ;;
    *ControlGroup*) echo /group ;;
  esac
  """

  @limits %{
    "memory.max" => "4294967296",
    "memory.swap.max" => "0",
    "cpu.max" => "200000 100000",
    "pids.max" => "512"
  }

  def setup do
    # Socket names are short, so the usual folder of a test would be too long.
    dir = Path.join(System.tmp_dir!(), "e" <> PerimetrCloud.Files.random(4))
    [home, package, bin] = for name <- ~w(h p b), do: Path.join(dir, name)
    for path <- [dir, home, package, bin], do: {File.mkdir!(path), File.chmod!(path, 0o700)}
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Vendor.folder(home))

    programs =
      for {name, text} <- [systemd_run: @systemd_run, systemctl: @systemctl], into: %{} do
        path = Path.join(bin, to_string(name))
        File.write!(path, text)
        File.chmod!(path, 0o700)
        {name, path}
      end

    group = Path.join(bin, "group")
    File.mkdir!(group)
    for {name, value} <- @limits, do: File.write!(Path.join(group, name), value <> "\n")
    %{home: home, package: package, bin: bin, programs: Map.put(programs, :cgroup, bin)}
  end
end
