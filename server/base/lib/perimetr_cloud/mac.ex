defmodule PerimetrCloud.Mac do
  @moduledoc """
  What macOS tells about processes, memory and disks. It has no `/proc`.

  Only programs of the system are asked, each by its full path.
  """
  import PerimetrCloud.Refused, only: [need!: 2]
  alias PerimetrCloud.{Refused, System}

  @unclear "the processes of this server could not be examined"

  @doc "The number of this user. It cannot change while we run."
  def uid do
    with nil <- :persistent_term.get({__MODULE__, :uid}, nil) do
      uid = "/usr/bin/id" |> System.run!(["-u"]) |> String.trim() |> String.to_integer()
      :persistent_term.put({__MODULE__, :uid}, uid)
      uid
    end
  end

  def alive?(pid), do: owner(pid) != nil

  @doc "Whether a process works in the folder `data` and listens on this local port."
  def serves?(data, pid, port) do
    files = files(["-p", "#{pid}"])
    place = place(data)

    Enum.any?(files, &at?(&1, place)) and
      Enum.any?(files, &(&1["n"] == "127.0.0.1:#{port}" and &1["state"] == "LISTEN"))
  end

  @doc """
  Whether any process of this user works in the folder `data`.

  A process of ours with the number `pid` that is not told counts as one.
  """
  def holds?(data, pid) do
    files = files(["-u", "#{uid()}", "-d", "cwd"])
    place = place(data)
    told = MapSet.new(files, & &1["p"])
    # We are one of these processes, so an answer without us is not complete.
    need!(Elixir.System.pid() in told, @unclear)

    Enum.any?(files, &at?(&1, place)) or
      ("#{pid}" not in told and owner(pid) == uid())
  end

  @doc "The numbers of all processes of this user that run one of these program files."
  def running(programs) do
    files = files(["-u", "#{uid()}", "-d", "txt"])
    need!(Enum.any?(files, &(&1["p"] == Elixir.System.pid())), @unclear)
    places = MapSet.new(programs, &place/1)
    for file <- files, number(file) in places, uniq: true, do: file["p"]
  end

  @doc "Total resident memory in bytes of the given process numbers."
  def rss([]), do: 0

  def rss(pids) do
    case System.run("/bin/ps", ["-o", "rss=", "-p", Enum.join(pids, ",")]) do
      {output, status} when status in [0, 1] ->
        output
        |> String.split()
        |> Enum.map(&String.to_integer/1)
        |> Enum.sum()
        |> Kernel.*(1024)

      _ ->
        0
    end
  end

  @doc "Free bytes for this user on the disk of a folder."
  def free!(folder) do
    output = System.run!("/bin/df", ["-Pk", folder], merge: false, timeout: 5_000)
    [_, kib] = Regex.run(~r/\s\d+\s+\d+\s+(\d+)\s+\d+%/, output)
    String.to_integer(kib) * 1024
  end

  @doc "Bytes that programs can get: free pages and those that only repeat a file."
  def memory do
    output = System.run!("/usr/bin/vm_stat", [])
    [_, size] = Regex.run(~r/page size of (\d+) bytes/, output)

    pages =
      for name <- ["Pages free", "File-backed pages"] do
        [_, count] = Regex.run(~r/^#{name}:\s+(\d+)\./m, output)
        String.to_integer(count)
      end

    Enum.sum(pages) * String.to_integer(size)
  end

  # One that has ended and only waits to be collected is gone.
  defp owner(pid) do
    case System.run("/bin/ps", ["-o", "uid=", "-o", "stat=", "-p", "#{pid}"]) do
      {"", 1} ->
        nil

      {output, 0} ->
        case String.split(output) do
          [_, "Z" <> _] -> nil
          [uid, _] -> String.to_integer(uid)
        end

      _ ->
        raise Refused, @unclear
    end
  end

  # A file is compared by its number: lsof may write its name in another way.
  defp place(data) do
    %{inode: inode, major_device: device} = File.stat!(data)
    {device, inode}
  end

  defp at?(file, place), do: file["f"] == "cwd" and number(file) == place

  defp number(%{"D" => "0x" <> device, "i" => inode}),
    do: {String.to_integer(device, 16), String.to_integer(inode)}

  defp number(_), do: nil

  # lsof writes one value in a line, its first letter says which. A file begins
  # with `f`; the process `p` before it is the same for all that follow. The status
  # is 1 also when only a part of the question had no answer.
  defp files(which) do
    case System.run("/usr/sbin/lsof", ["-w", "-b", "-nP", "-a"] ++ which ++ ["-FpfDinT"]) do
      {output, status} when status in [0, 1] ->
        output
        |> String.split("\n", trim: true)
        |> Enum.reduce({nil, []}, &line/2)
        |> elem(1)

      _ ->
        raise Refused, @unclear
    end
  end

  defp line("p" <> pid, {_, files}), do: {pid, files}
  defp line("f" <> name, {pid, files}), do: {pid, [%{"p" => pid, "f" => name} | files]}

  defp line("TST=" <> state, {pid, [file | rest]}),
    do: {pid, [Map.put(file, "state", state) | rest]}

  defp line(<<key::binary-1, value::binary>>, {pid, [file | rest]}) when key in ["D", "i", "n"],
    do: {pid, [Map.put(file, key, value) | rest]}

  defp line(_, all), do: all
end
