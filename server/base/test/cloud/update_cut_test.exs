defmodule PerimetrCloud.UpdateCutTest do
  # An update may be cut off at any moment: the terminal is closed, the computer loses its power.
  # Copies of the modules that change something count their steps here and die before a given one.
  use ExUnit.Case, async: false
  @moduletag :unix
  @moduletag timeout: 600_000
  import ExUnit.CaptureIO
  alias PerimetrCloud.{Files, Refused}

  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)
  @next String.duplicate("c", 40)
  @suffixes %{Systemd: [".service", "-copy.service", "-copy.timer"], Launchd: [".plist"]}

  defmodule Steps do
    def step do
      case Process.get(:cut) do
        nil -> :ok
        0 -> Process.exit(self(), :kill)
        left -> Process.put(:cut, left - 1)
      end
    end

    def atomic!(path, data, mode \\ 0o600), do: step() && Files.atomic!(path, data, mode)
    def rm(path), do: step() && File.rm(path)
    def rm!(path), do: step() && File.rm!(path)
    def rm_rf!(path), do: step() && File.rm_rf!(path)
  end

  defmodule Host do
    @moduledoc "A computer whose service runs what its unit named at the start."
    def get(key), do: Agent.get(__MODULE__, & &1[key])
    def set(values), do: Agent.update(__MODULE__, &Map.merge(&1, Map.new(values)))

    def units, do: get(:units)
    def linger?, do: true
    def domain, do: "gui/501"
    def stop_orphan(_), do: :ok

    def systemctl(["is-active" | _]),
      do: if(get(:running), do: {"active\n", 0}, else: {"inactive\n", 3})

    def systemctl([action | _] = args) do
      step(args)
      if action == "start", do: start()
      if action == "stop" or match?(["disable", "--now" | _], args), do: stop(), else: {"", 0}
    end

    def launchctl([action | _] = args) do
      unless action == "print", do: step(args)

      case action do
        "print" -> if get(:running), do: {"\tstate = running\n", 0}, else: {"", 113}
        "bootout" -> stop()
        "bootstrap" -> start() && {"", 0}
        _ -> {"", 0}
      end
    end

    def create(state, copies) do
      step(:copy)
      if get(:full), do: raise(Refused, "no space")
      true = File.exists?(Path.join(state, "installation.json"))
      {:ok, Path.join(copies, "copy")}
    end

    def wait_ready(cfg, need) do
      step(:wait)
      build = PerimetrCloud.Install.build(cfg["revision"])
      data = Jason.decode!(File.read!(Path.join(cfg["home"], "state/installation.json")))
      works = get(:works)[cfg["revision"]]
      agreed = get(:running) == build and data["revision"] == cfg["revision"]
      if agreed and (works == :all or works == need), do: :ok, else: {:error, "no answer"}
    end

    # The service still runs while it is asked to stop, and may not do it at all.
    defp stop do
      if get(:running) == PerimetrCloud.Install.build(String.duplicate("b", 40)),
        do: get(:stopping).()

      if get(:stuck), do: {"busy", 5}, else: set(running: nil) && {"", 0}
    end

    defp start do
      text = units() |> File.ls!() |> Enum.find(&(&1 =~ ~r/cloud\.(service|plist)$/))
      [_, build] = Regex.run(~r"/releases/([0-9a-f]{12})/", File.read!(Path.join(units(), text)))
      set(running: build)
    end

    defp step(entry) do
      Steps.step()
      Agent.update(__MODULE__, &Map.update!(&1, :log, fn log -> log ++ [entry] end))
    end
  end

  setup_all do
    ~w(launchd install update)
    |> Enum.map_join("\n", fn name ->
      File.read!(Path.expand("../../lib/perimetr_cloud/#{name}.ex", __DIR__))
      |> String.replace(~r/alias PerimetrCloud\.\{(.*)Install, /, "alias Cut.Install\n\\0")
      |> String.replace(~r/(alias PerimetrCloud\.\{.*)Install, /, "\\1")
      |> String.replace(~r/PerimetrCloud\.(Update|Install|Systemd|Launchd)\b/, "Cut.\\1")
      |> String.replace("Files.atomic!(", "#{inspect(Steps)}.atomic!(")
      |> String.replace("File.rm", "#{inspect(Steps)}.rm")
    end)
    |> Code.compile_string()

    :ok
  end

  setup do
    top = System.tmp_dir!() |> Path.join("cut-" <> Files.random(6)) |> Path.expand()
    start = %{units: Path.join(top, "units"), log: []}
    start_supervised!(%{id: Host, start: {Agent, :start_link, [fn -> start end, [name: Host]]}})
    before = Application.get_env(:perimetr_base, :cloud)

    on_exit(fn ->
      Application.put_env(:perimetr_base, :cloud, before)
      File.rm_rf!(top)
    end)

    %{top: top, home: Path.join(top, "cloud"), units: Path.join(top, "units")}
  end

  # The copies, see `setup_all`.
  defp cut(name), do: Module.concat("Cut", name)
  defp install, do: cut(:Install)
  defp build(revision), do: PerimetrCloud.Install.build(revision)

  ## The computer before the update

  # The unit files of 0.2.3 are not what this release would write.
  defp server!(c, services, kind) do
    parts = [host: Host, backup: Host, office: Host, services: cut(services)]
    Application.put_env(:perimetr_base, :cloud, parts)
    File.rm_rf!(c.top)
    for path <- [c.top, c.home, c.units], do: Files.mkdir!(path)
    File.mkdir_p!(Path.join(c.home, "state/data"))
    File.write!(Path.join(c.home, "state/ca.crt"), "PEM")
    data!(c, @old)
    cfg = %{"home" => c.home, "name" => "perimetr-cloud", "ip" => "192.168.50.4", "port" => 8443}
    more = %{"clients" => "192.168.50.0/24", "copies" => Path.join(c.home, "copies")}
    cfg = cfg |> Map.merge(more) |> Map.put("revision", @old)
    install().save!(cfg)
    install().write_profile!(cfg)

    unless kind == :removed do
      install().write_units!(cfg)

      for name <- File.ls!(c.units),
          do: File.write!(Path.join(c.units, name), "\n# as 0.2.3 wrote it\n", [:append])
    end

    Host.set(running: if(kind == :running, do: build(@old)), log: [], full: false)
    Host.set(stuck: false, stopping: fn -> :ok end)
    %{units: units(c), files: File.ls!(c.home)}
  end

  defp data!(c, revision) do
    meta = %{revision: revision, root: Path.join(c.home, "state")}
    File.write!(Path.join(c.home, "state/installation.json"), Jason.encode!(meta))
  end

  defp data(c),
    do: Jason.decode!(File.read!(Path.join(c.home, "state/installation.json")))["revision"]

  defp units(c),
    do:
      for(name <- File.ls!(c.units), into: %{}, do: {name, File.read!(Path.join(c.units, name))})

  ## `perimetr update`

  # `works` is what the new build gets to. Dies before the step `cut`.
  defp update(c, revision, works, cut \\ nil) do
    Host.set(works: %{@old => :all, revision => works}, full: works == :full)

    {_, ref} =
      spawn_monitor(fn ->
        cfg = install().load!(c.home)
        Process.put(:cut, cut)

        result =
          try do
            if cfg["revision"] == revision,
              do: :same,
              else: cut(:Update).run(cfg, revision) && :ok
          rescue
            error in Refused -> {:refused, error.message}
          end

        Process.delete(:cut)
        exit({:done, result})
      end)

    receive do
      {:DOWN, ^ref, _, _, :killed} -> :cut
      {:DOWN, ^ref, _, _, {:done, result}} -> result
      {:DOWN, ^ref, _, _, reason} -> flunk("the update crashed: #{inspect(reason)}")
    end
  end

  # What the running service does when nobody waits for the new build any more.
  defp finish(c, revision, cut \\ nil) do
    later!(c, 24 * 60)

    {_, ref} =
      spawn_monitor(fn ->
        Process.put(:cut, cut)
        cut(:Update).finish(c.home, revision)
      end)

    receive do
      {:DOWN, ^ref, _, _, :killed} -> :cut
      {:DOWN, ^ref, _, _, :normal} -> :ok
      {:DOWN, ^ref, _, _, reason} -> flunk("the service crashed: #{inspect(reason)}")
    end
  end

  # So many minutes later; the time that was given stays what it is.
  defp later!(c, minutes) do
    path = Path.join(c.home, "update-trial.json")

    with {:ok, raw} <- File.read(path) do
      mark = Map.update!(Jason.decode!(raw), "at", &(&1 - minutes * 60))
      File.write!(path, Jason.encode!(mark))
    end
  end

  # Cut off while it waits for the new version, which goes on running.
  defp waiting!(c, services, kind, cut \\ 0) do
    before = server!(c, services, kind)
    assert update(c, @new, :all, cut) == :cut
    if Host.get(:running) == build(@new), do: before, else: waiting!(c, services, kind, cut + 1)
  end

  # Calls `work` for every step at which the update can be cut off.
  defp every_cut(c, services, kind, revision, works, cut \\ 0, work) do
    before = server!(c, services, kind)

    if update(c, revision, works, cut) == :cut do
      closed!(c)
      work.(before, {services, kind, works, cut})
      every_cut(c, services, kind, revision, works, cut + 1, work)
    else
      cut
    end
  end

  defp closed!(c) do
    path = Path.join(c.home, "update-previous.json")

    if File.exists?(path) do
      assert File.stat!(path).mode == File.stat!(Path.join(c.home, "config.json")).mode
      assert {:ok, %{"units" => _}} = path |> File.read!() |> Jason.decode()
    end
  end

  # What starts after this cut, when the computer does, may write for the other computers
  # only when it is the version of the settings or knows that it is on trial.
  defp on_trial!(c, at) do
    {_, text} =
      Enum.find(units(c), {nil, ""}, fn {name, _} -> name =~ ~r/cloud\.(service|plist)$/ end)

    data = data(c)

    if text =~ "/releases/#{build(data)}/" and data != settings(c),
      do: assert(cut(:Update).trial(c.home, data) != nil, inspect(at))
  end

  defp settings(c), do: install().load!(c.home)["revision"]
  defp accepted?(c, revision), do: settings(c) == revision

  defp returned!(c, before, kind, at) do
    assert {data(c), settings(c)} == {@old, @old}, inspect(at)
    assert File.read!(Path.join(c.home, "perimetr")) =~ build(@old), inspect(at)
    assert units(c) == before.units, inspect(at)
    assert Host.get(:running) == if(kind != :removed, do: build(@old)), inspect(at)
    assert Enum.sort(File.ls!(c.home)) == Enum.sort(before.files), inspect(at)
  end

  defp updated!(c, revision, at) do
    assert {data(c), settings(c), Host.get(:running)} == {revision, revision, build(revision)},
           inspect(at)

    assert File.read!(Path.join(c.home, "perimetr")) =~ build(revision), inspect(at)
    refute Enum.any?(units(c), fn {_, text} -> text =~ "0.2.3" or text =~ build(@old) end)
    refute File.exists?(Path.join(c.home, "update-previous.json")), inspect(at)
  end

  for services <- [:Systemd, :Launchd], kind <- [:running, :stopped, :removed] do
    describe "#{services}, a server that was #{kind}:" do
      @describetag services: services, kind: kind

      test "cut off at any step, the next update works or the previous version does", c do
        %{services: services, kind: kind} = c

        # The first attempt gets ready or is already returning when it is cut off.
        steps =
          for works <- [:all, :none] do
            every_cut(c, services, kind, @new, works, fn _, at ->
              {_, _, _, cut} = at

              # Then the same version again, or one that was released since.
              for {revision, again} <- [
                    {@new, :all},
                    {@new, :none},
                    {@next, :all},
                    {@next, :none}
                  ] do
                before = server!(c, services, kind)
                assert update(c, @new, works, cut) == :cut
                at = {at, revision, again}

                cond do
                  # Accepted before it was cut off. What was kept belongs to the version before.
                  accepted?(c, @new) ->
                    now = units(c)
                    Host.set(works: %{@new => :all})

                    case {update(c, revision, again), revision, again} do
                      {result, @new, _} -> assert result == :same
                      {result, _, :all} -> assert result == :ok
                      {result, _, _} -> assert {:refused, _} = result
                    end

                    if revision == @next and again == :none,
                      do:
                        assert({units(c), data(c), settings(c)} == {now, @new, @new}, inspect(at))

                  again == :all ->
                    assert update(c, revision, :all) == :ok, inspect(at)
                    updated!(c, revision, at)

                  true ->
                    assert {:refused, text} = update(c, revision, :none), inspect(at)
                    told = if kind == :removed, do: "nothing was changed", else: "is running"
                    assert text =~ told, inspect(at)
                    returned!(c, before, kind, at)
                end
              end
            end)
          end

        # It was cut at every file and every command.
        assert Enum.min(steps) > 8 + 2 * length(@suffixes[services])
      end

      test "cut off twice, the previous version still returns", c do
        %{services: services, kind: kind} = c

        every_cut(c, services, kind, @new, :none, fn _, {_, _, _, first} ->
          for second <- 0..60//3 do
            before = server!(c, services, kind)
            assert update(c, @new, :none, first) == :cut

            case update(c, @next, :none, second) do
              :cut -> assert {:refused, _} = update(c, @new, :none)
              {:refused, _} -> :ok
            end

            returned!(c, before, kind, {first, second})
          end
        end)
      end

      test "cut off twice at any steps, whatever starts then knows that it is on trial", c do
        %{services: services, kind: kind} = c

        every_cut(c, services, kind, @new, :none, fn _, {_, _, _, first} ->
          on_trial!(c, first)

          for works <- [:none, :full] do
            Enum.find(0..100, fn second ->
              server!(c, services, kind)
              assert update(c, @new, :none, first) == :cut
              result = update(c, @next, works, second)
              on_trial!(c, {first, works, second})
              result != :cut
            end)
          end
        end)
      end

      test "cut off, the service finishes the update itself, and may be cut off in that", c do
        %{services: services, kind: kind} = c

        steps =
          Enum.find(0..20, fn cut ->
            for again <- [:finish, @new, @next] do
              before = waiting!(c, services, kind)
              done = finish(c, @new, cut)
              at = {cut, done, again}
              # Nothing leaves for the other computers before the settings name this version.
              marked = File.exists?(Path.join(c.home, "update-trial.json"))
              assert marked or accepted?(c, @new), inspect(at)

              case again do
                :finish ->
                  assert finish(c, @new) == :ok
                  updated!(c, @new, at)
                  refute File.exists?(Path.join(c.home, "update-trial.json"))

                  if kind == :removed and services == :Systemd,
                    do: assert(["enable", "--now", "perimetr-cloud-copy.timer"] in Host.get(:log))

                revision ->
                  finished = accepted?(c, @new)
                  now = units(c)
                  result = update(c, revision, :none)

                  cond do
                    finished and revision == @new ->
                      assert result == :same

                    finished ->
                      assert {:refused, text} = result
                      assert text =~ "the previous version"
                      assert {data(c), settings(c), units(c)} == {@new, @new, now}, inspect(at)
                      assert Host.get(:running) == build(@new)

                    true ->
                      assert {:refused, _} = result
                      returned!(c, before, kind, at)
                  end
              end

              done
            end == [:ok, :ok, :ok]
          end)

        assert steps >= 4
      end

      test "an update that finished itself while it was being stopped goes on", c do
        %{services: services, kind: kind} = c
        waiting!(c, services, kind)
        cfg = install().load!(c.home)
        finish(c, @new)
        # Whoever updates has read the settings before.
        assert_raise Refused, ~r/finished by itself/, fn ->
          cut(:Update).run(cfg, @new)
        end

        assert {data(c), settings(c), Host.get(:running)} == {@new, @new, build(@new)}
      end

      # On a Mac the stop waits for a copy, and the site of the new version works all the time.
      test "however long the new version takes to stop, it does not pass during a return", c do
        %{services: services, kind: kind} = c
        before = server!(c, services, kind)
        test = self()

        Host.set(
          stopping: fn ->
            later!(c, 15 + 120 + 10)
            send(test, {:passed, cut(:Update).finish(c.home, @new), settings(c)})
          end
        )

        assert {:refused, _} = update(c, @new, :site)
        assert_received {:passed, false, @old}
        returned!(c, before, kind, :waited)
      end

      test "a version that passed in the very moment of the return stays", c do
        %{services: services, kind: kind} = c
        server!(c, services, kind)
        # It has looked at the mark before the return wrote its own.
        Host.set(stopping: fn -> later!(c, 24 * 60) && cut(:Update).finish(c.home, @new) end)
        assert {:refused, text} = update(c, @new, :site)
        assert text =~ "cannot return; the new version is running"
        updated!(c, @new, :passed)
      end

      test "without space for a copy no half of a return is started", c do
        %{services: services, kind: kind} = c

        every_cut(c, services, kind, @new, :none, fn before, at ->
          assert {:refused, text} = update(c, @new, :full)
          assert text =~ "no space"
          running = Host.get(:running)
          assert running in [nil, build(data(c))], inspect(at)
          if kind != :removed, do: assert(running, inspect(at))
          assert {:refused, _} = update(c, @new, :none)
          returned!(c, before, kind, at)
        end)
      end
    end
  end

  for services <- [:Systemd, :Launchd] do
    @tag services: services
    test "#{services}: a new version that cannot be stopped keeps its data until later", c do
      before = server!(c, c.services, :running)
      Host.set(stopping: fn -> Host.set(stuck: true) end)
      assert {:refused, text} = update(c, @new, :site)
      assert text =~ "cannot be stopped now"
      assert {data(c), settings(c), Host.get(:running)} == {@new, @old, build(@new)}
      refute Enum.any?(units(c), fn {_, text} -> text =~ "0.2.3" end)

      # Later it stops, and the next attempt fails as well.
      Host.set(stuck: false, stopping: fn -> :ok end)
      assert {:refused, _} = update(c, @new, :none)
      returned!(c, before, :running, :later)

      # Or nobody comes back: then it passes, but not as early as usual.
      server!(c, c.services, :running)
      Host.set(stopping: fn -> Host.set(stuck: true) end)
      assert {:refused, _} = update(c, @new, :site)
      later!(c, 21)
      refute cut(:Update).finish(c.home, @new)
      later!(c, 180)
      assert cut(:Update).finish(c.home, @new)
      updated!(c, @new, :passed)
    end
  end

  ## Cut off by a program that kept nothing

  # `data` and the unit files as the program of 0.2.3 leaves them.
  defp left!(c, units, data) do
    server!(c, c.services, :running)
    cfg = install().load!(c.home)
    install().write_units!(%{cfg | "revision" => units})
    data!(c, data)
    Host.set(running: build(units), log: [])
  end

  for services <- [:Systemd, :Launchd] do
    describe "#{services}, without a record of the previous version:" do
      @describetag services: services

      test "the update says so before it stops anything, and the new version stays", c do
        for units <- [@new, @next], data <- [@old, @new] do
          left!(c, units, data)
          told = capture_io(fn -> assert update(c, @new, :all, 0) == :cut end)
          assert told =~ "the previous version cannot return"
          assert Host.get(:log) == [] and Host.get(:running) == build(units)

          # The site works, the editor does not.
          capture_io(fn ->
            assert {:refused, text} = update(c, @new, :site)
            assert text =~ "cannot return; the new version is running"
          end)

          assert {data(c), Host.get(:running), settings(c)} == {@new, build(@new), @old}

          assert Enum.all?(units(c), fn {name, text} -> name =~ "timer" or text =~ build(@new) end)

          # Its data leaves for other computers only when it is sure to stay.
          assert File.exists?(Path.join(c.home, "update-trial.json"))
          capture_io(fn -> assert update(c, @new, :all) == :ok end)
          updated!(c, @new, {units, data})
        end
      end

      test "an unfinished update to another version has to be finished first", c do
        left!(c, @next, @next)
        assert {:refused, text} = update(c, @new, :all)
        assert text =~ "nothing was changed"
        assert text =~ "#{c.home}/releases/#{build(@next)}/bin/perimetr install"
        assert {Host.get(:log), Host.get(:running)} == {[], build(@next)}
        # The command does it.
        capture_io(fn -> assert update(c, @next, :all) == :ok end)
        updated!(c, @next, :finished)
      end
    end
  end
end
